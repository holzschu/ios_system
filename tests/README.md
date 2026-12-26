# Base64 filter

`base64.sh` compares the real command's CLI output with macOS `/usr/bin/base64` for empty, binary and large inputs, decode aliases, arbitrary wrap widths and files. It checks error status and stderr separately: diagnostic wording is not part of the byte comparison. `base64-driver.c` supplies only the host stream boundary; the command and getopt implementations are compiled unchanged.

```sh
mkdir -p .build/base64
clang -std=gnu11 -Wall -Wextra -Werror -Wno-deprecated-non-prototype -include stdlib.h -I . tests/base64-driver.c file_cmds/base64/b64.c getopt.c getopt_long.c -lresolv -o "$PWD/.build/base64/base64"
bash tests/base64.sh "$PWD/.build/base64/base64"
```

The original command fails the first comparison: `printf x | base64` emits a usage banner instead of `eA==` followed by a newline. The decoder also has a regression for a partial quartet followed by more than one input buffer of whitespace; the expected decoded byte is literal because macOS itself stalls on that input.

In a-Shell, copy `base64-device.sh` into a writable directory, then run `sh base64-device.sh` from a fresh directory on both Simulator and device. It uses the registered command and checks pipelines, binary data, files, failures and re-entry after options and errors. Comparisons use `diff`, which a-Shell registers; it does not register `cmp`. Its `base64-device-check` directory must not exist before the run.

The command now encodes stdin by default and uses macOS wrapping: no internal line breaks unless requested, with a final newline (including empty input when wrapping is disabled). `-d`, `-D`, `--decode`, `-i`/`--input`, `-o`/`--output`, `-b`/`--break`, and `-w`/`--wrap` are supported. `-` selects the corresponding standard stream. Positional input and output files, `-e`, `-l<num>` (minimum 4, rounded down to a multiple of 4), and `-?` remain accepted. The old default wrap width of 72 is replaced by 0; use `-l72` to request it. Malformed base64 is no longer silently discarded. The obsolete `-t` option, which printed Windows batch-test instructions, is removed. Decoding follows macOS bintrans behavior, including its handling of incomplete trailing quartets; it is not a strict input validator.

# Native worker process dispatch

`worker-process-control.m` is an embedding fixture for the native process ABI. It checks Darwin fallback without a worker, logical PID lookup and errno with a worker, rejection of logical group 1 without sending a broadcast request, and foreground publication across two sessions. It supplies only the embedding app's worker callback and pane PID mirror; it does not launch an extension worker.

Build and run using the framework and Simulator commands below. Compile the fixture with both `-I .` and `-I ios_system`, add `-fobjc-arc -Wl,-export_dynamic`, and substitute `tests/worker-process-control.m` for `tests/window-size.m`. Use the same executable with each framework. The base exits 3 with `missing native process or foreground entry point`. The candidate exits 0 and prints `PASS: native process dispatch, Darwin fallback and session foreground publication`.

# Logical terminal and foreground resize

`logical-terminal.m` uses a socket pair and supplies the embedding app's terminal callback. It checks termios and foreground groups through both libc and `ioctl`, duplex `/dev/tty` duplication, refusal of `O_NONBLOCK`, and `TIOCGWINSZ`. An unrelated pipe must still report `ENOTTY`. The base exits 5 with `logical socket did not expose terminal attributes`; the candidate exits 0. This exercises the native ABI, not the app's descriptor authentication.

`foreground-resize.m` runs a registered outer command that stays in the legacy thread slots while its nested command publishes its own foreground PID. The nested command reports `SIGWINCH` through a pipe. The base exits 3; the candidate exits 0 with `PASS: foreground nested command received SIGWINCH`.

Build and launch the fixtures like `worker-process-control.m`, using a separate check directory for each. For the resize test, create the following registry beside its executable before launching:

```sh
plutil -create xml1 commandDictionary.plist
plutil -insert resize-outer -json '["MAIN","resize_outer_main","","none"]' commandDictionary.plist
plutil -insert resize-child -json '["MAIN","resize_child_main","","none"]' commandDictionary.plist
```

# Session window size

`window-size.m` calls the public session APIs against the real ios_system framework. It checks independent sessions, reading from a thread without session TLS, resize, closed and unknown sessions, invalid arguments and unchanged outputs on errors.

Build the framework and test executable, then run on an explicitly selected booted Simulator:

```sh
xcodebuild -project ios_system.xcodeproj -target ios_system -configuration Release -sdk iphonesimulator -jobs 2 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO SYMROOT="$PWD/.build/window-size" OBJROOT="$PWD/.build/window-size-obj" build
mkdir -p .build/window-size-check/Frameworks
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework .build/window-size-check/Frameworks/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios14.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -Wall -Wextra -Werror -I ios_system -F .build/window-size/Release-iphonesimulator -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks tests/window-size.m -o .build/window-size-check/window-size
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/window-size-check/window-size"
```

Xcode 27 rejects deployment targets below iOS 15 in its build planner. For that SDK, pass `IPHONEOS_DEPLOYMENT_TARGET=15.0` to the local framework build and use `arm64-apple-ios15.0-simulator` for the test executable. This does not change the framework project's deployment settings. A run on a newer Simulator does not qualify runtime behavior on older iOS versions.

The caller must keep the queried session alive and coordinate session creation/closure with other users of the session APIs.

# Command signal handlers

`signal-handlers.m` loads a real command framework through `ios_system`. It checks that command-installed SIGINT, SIGUSR1 and SIGWINCH handlers are removed at command completion, the previous mask and flags are restored, and ignored or unrelated host dispositions survive. It uses synchronous command completion so assertions run after cleanup.

After building `ios_system.framework` as above, prepare the command fixture and executable (the paths below use the same framework build directory):

```sh
mkdir -p .build/signal-handlers/Frameworks/SignalHandler.framework
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework .build/signal-handlers/Frameworks/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -Wall -Wextra -Werror -dynamiclib tests/signal-handler-command.c -install_name @rpath/SignalHandler.framework/SignalHandler -o .build/signal-handlers/Frameworks/SignalHandler.framework/SignalHandler
plutil -create xml1 .build/signal-handlers/commandDictionary.plist
plutil -insert signal-handler -json '["@rpath/SignalHandler.framework/SignalHandler","signal_handler_main","","none"]' .build/signal-handlers/commandDictionary.plist
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -fobjc-arc -Wall -Wextra -Werror -I ios_system -F .build/signal-handlers/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks tests/signal-handlers.m -o .build/signal-handlers/signal-handlers
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/signal-handlers/signal-handlers"
```

A successful run exits 0 and prints `PASS: command handlers restored; masks, flags, unrelated handlers and shared-command signals preserved`. The unpatched framework fails the first SIGINT restoration assertion.

The same executable starts two commands from one framework through separate public sessions. Both commands save their dispositions before installing SIGINT/SIGWINCH handlers; after one command finishes, SIGWINCH and `ios_kill` must still reach the survivor, and the last cleanup must restore the host handlers. Run the staggered variant too, where the second command starts after the first installs its handlers:

```sh
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/signal-handlers/signal-handlers" --staggered
```

The staggered run exits 0 and prints `PASS: staggered shared commands preserve signals and restore host handlers`. Before shared-image lifetime tracking, both variants fail. On Xcode 27.1 the framework build additionally used `OTHER_CFLAGS='$(inherited) -Wno-int-conversion'` for existing source diagnostics; no production build setting was changed. Signal dispositions remain process-wide; callers must still coordinate concurrent changes to the same signal by different images.

# Detached command cwd restoration

`cwd-order.m` starts a detached command that changes directory, waits through the public `ios_waitpid` API, then runs a relative write. The file must appear in the shell's original directory. The test delays only `NSFileManager` directory restoration to expose premature completion, retaining its real side effects.

Build the framework as above, then compile and run this regression on an owned Simulator. Use a fresh result directory each time:

```sh
mkdir -p .build/cwd-check/Frameworks .build/cwd-check/result
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework .build/cwd-check/Frameworks/
cp Resources/commandDictionary.plist .build/cwd-check/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/cwd-check/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/cwd-order.m -o .build/cwd-check/cwd-order
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/cwd-check/cwd-order" "$PWD/.build/cwd-check/result"
```

Expected: exit 0 and `relative write: shell=1 command=0 PASS`. Without the restoration-order fix: exit 1 and `relative write: shell=0 command=1 FAIL`. The ten-second alarm bounds a stalled command wait. This Simulator test does not qualify physical-device behavior.
# Reselecting session streams

`session-streams.m` creates two sessions, installs caller streams in the first, selects the second and reselects the first. It checks the public input descriptor and runs a registered command whose exact `SESSION\n` output must reach the original caller stream. It clears the caller thread's TLS streams before dispatch so the selected session supplies them.

Use the framework build and test compiler command above, replacing the source and executable name with `session-streams.m` and `session-streams`, adding `-fobjc-arc -Wl,-export_dynamic`, and copying `Resources/commandDictionary.plist` next to the executable. Success prints `bytes=8 PASS`; the broken session reselection resets stdin to fd 0 and leaves the capture empty. Session-list initialization must finish before concurrent use, and callers must keep sessions alive while commands or window-size readers use them.
# Native terminal detection

`native-tty.m` uses a real socket pair and the public session/stream APIs. The same executable resolves `ios_useNativeTTY` with `dlsym`, so it also runs against an unmodified framework. It verifies the default virtual terminal, actual socket descriptor state after opting in, and restoration of the default after opting out.

Build and run on an explicitly selected booted Simulator:

```sh
xcodebuild -project ios_system.xcodeproj -scheme ios_system -configuration Release -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/native-tty -jobs 2 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 build
mkdir -p .build/native-tty-check/Frameworks
cp -R .build/native-tty/Build/Products/Release-iphonesimulator/ios_system.framework .build/native-tty-check/Frameworks/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/native-tty-check/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks tests/native-tty.m -o .build/native-tty-check/native-tty
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/native-tty-check/native-tty"
```

The baseline exits 1 with `native=1/1/1 descriptor=1`. The patched framework exits 0 with `default=1 native=0/0/0 descriptor=0 restored=1 PASS`. This socket test does not qualify physical-device behavior or PTY support.
# Caller-owned streams

`owned-streams.m` exercises `ios_system`, a registered shell command and the additive stream registration API. The same executable runs against an unmodified framework by resolving the new functions with `dlsym`: without registration, command cleanup closes all three caller streams and the test exits 1. With registration, it checks that all descriptors remain open, appends output, reads the exact combined bytes and closes the streams itself. It substitutes no ios_system implementation.

From the repository root, build and run on an explicitly selected booted Simulator:

```sh
xcodebuild -project ios_system.xcodeproj -scheme ios_system -configuration Release -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/owned-streams -jobs 2 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 build
mkdir -p .build/owned-streams-check/Frameworks
cp -R .build/owned-streams/Build/Products/Release-iphonesimulator/ios_system.framework .build/owned-streams-check/Frameworks/
cp Resources/commandDictionary.plist .build/owned-streams-check/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/owned-streams-check/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/owned-streams.m -o .build/owned-streams-check/owned-streams
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/owned-streams-check/owned-streams"
```

The command dictionary must be next to the executable because command registration uses the main bundle's stock resource. The regression prints `caller streams still open: 3/3 PASS` and `caller stream read/write/close: PASS` on success. This test covers caller-owned FILE lifetime; interactive input leases and command-tree cancellation require separate tests.

# Owned command cancellation

`owned-cancellation.m` starts a registered native parent, whose child redirects all three streams, then cancels the registration through `ashell_cancel_owned_streams`. It waits through cleanup, unregisters, registers the same caller streams again and checks the next command's exact output. The registration follows descendants even when none of their streams match the original FILEs. Cancellation is sticky until unregistering; commands must reach pthread cancellation points. Stop dispatch before waiting or unregistering, and serialize those operations with cancellation.

Use the framework build and test compiler command above, replacing `owned-streams.m` and the executable name with `owned-cancellation.m` and `owned-cancellation`. Keep the command dictionary beside the executable. Pass an existing disposable directory for the child's redirected files:

```sh
mkdir -p .build/owned-cancellation-check/run
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/owned-cancellation-check/owned-cancellation" "$PWD/.build/owned-cancellation-check/run"
```

Against the caller-owned-stream baseline without cancellation, the same executable exits 124 after five seconds. With cancellation it exits 0 and prints `redirected child cancelled; next command exact output: PASS`. This test does not qualify physical-device behavior or cancellation of native code without cancellation points.

With the Dash frameworks on the probe’s run path, append `dash` to the probe invocation to cancel a nested shell while the only interpreter is busy. The next `ios_fork` and Dash command must complete and print exactly `NEXT` followed by a newline. Without launch protection the parent can deadlock on the PID lock during cancellation.

Append `join` instead to cancel a synchronous caller while its Dash child is still running. The caller must exit before the child is released. After the child finishes, the next command in the same session must finish before `ios_system` returns.

For a check that the auxiliary thread is released exactly once, run this from the same directory as the cancellation build. The simulator interposer observes successful OS joins and detaches of the child. Expect `auxiliary thread releases: 1` before the next dispatch.

```sh
out="$PWD/.build/owned-cancellation-check"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -Wall -Wextra -Werror -dynamiclib tests/owned-cancellation-hook.c -o "$out/observe.dylib"
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$out/observe.dylib" xcrun simctl spawn "$SIMULATOR_UDID" "$out/owned-cancellation" "$out/run" join
```

Run `owned-streams.m` with the same interposer and `async` to pause the dispatcher at its output flush. Even after the child PID completes, the owner must still wait for the dispatcher. Expect `streams idle during dispatch flush=0` and both stream checks to pass.

```sh
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$out/observe.dylib" xcrun simctl spawn "$SIMULATOR_UDID" "$out/owned-streams" async
```

Build `auxiliary-wait.m` like `owned-cancellation.m` and run it without arguments or an interposer. It pauses the auxiliary inside Foundation during cwd restoration. A synchronous caller must wait until the auxiliary has restored the original PID. Expect `returned early=0 pid before=0 after=0`.

Run the same probe with `resize` and the interposer built above to let the auxiliary finish while the caller is delivering `SIGWINCH`. Expect `auxiliary alive during resize=1`. The `cancel` case cancels the caller during the auxiliary join and checks that the target stays alive through signal delivery and is released once. Expect `cancel during resize=1 releases=1`. The `completion` case pauses the auxiliary at detach. A nonblocking wait must return zero before the caller waits and closes the session.

```sh
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$out/observe.dylib" xcrun simctl spawn "$SIMULATOR_UDID" "$out/auxiliary-wait" resize
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$out/observe.dylib" xcrun simctl spawn "$SIMULATOR_UDID" "$out/auxiliary-wait" cancel
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$out/observe.dylib" xcrun simctl spawn "$SIMULATOR_UDID" "$out/auxiliary-wait" completion
```

Build `refused-coordination.m` the same way, with the Dash frameworks on the run path. Run it without arguments. The probe makes Foundation refuse a coordinated write before Dash starts. The caller waits while the diagnostic stream is blocked. Expect `waitpid during refusal diagnostic=0` and `refused=1 status=126 SIGWINCH=preserved next=23`. The parent must still replace itself via `ios_stage_command_exec` and report `stage=0 replaced=1 status=17`. The next Dash invocation uses the only interpreter slot and exits 23.

# Foreground command input

`input-lease.m` lends a pipe to a native command while keeping a separate command-tree registration. It sends `INPUT\n` and EOF, waits through cleanup, closes the input itself and checks that a subsequent command produces the exact combined `INPUT\nNEXT\n`. The same executable resolves `ashell_register_command_input` with `dlsym` and runs against the cancellation prerequisite without that API.

Use the caller-owned-stream framework build and test compiler commands above, replacing the test source and executable name with `input-lease.m` and `input-lease`. Keep the command dictionary next to the executable. The baseline exits 1 with `ABI=0 kept=0 bytes=11`: output completes but cleanup has closed the caller's input. The lease registration must keep that input open until the caller unregisters and closes it. Stop dispatch and wait for completion before unregistering; the input lease does not replace the command tree's cancellation registration. Hosts that call from an existing thread must install the intended session streams and command-thread TLS before each command.

Run the input fixture a second time with argument `cancel`. It keeps the pipe writer open, cancels through the original tree registration and expects only `NEXT\n` after cleanup. The fixture uses a cancellable `read` syscall; blocked stdio reads are not guaranteed to unwind on pthread cancellation. This variant catches a stdin-only registration incorrectly replacing the tree cancellation owner.
# Wasm stdin descriptor

`wasm-stdin-close.m` registers a stand-in producer `emit` and a consumer named `wasm` (the name `cleanup_function` special-cases), runs `emit | wasm` fifty times through `ios_system`, and compares the process's open descriptors before and after. Without the fix each pipeline leaves the read end of its pipe open.

Build the framework as above, then:

```sh
mkdir -p .build/wasm-stdin-check/Frameworks
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework .build/wasm-stdin-check/Frameworks/
cp Resources/commandDictionary.plist .build/wasm-stdin-check/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/wasm-stdin-check/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/wasm-stdin-close.m -o .build/wasm-stdin-check/wasm-stdin-close
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/wasm-stdin-check/wasm-stdin-close"
```

Expected: exit 0 and `descriptors after 50 pipelines: before=N after=N PASS`. Without the fix the count grows by about one per pipeline and the test exits 1. This Simulator test does not qualify physical-device behavior.

# Wasm command position

`wasm-command-order.m` starts a detached command through `ios_system`, pauses its external WASM-engine fixture after preparation, and lets `ios_full_waitpid(..., WNOHANG)` drain the host queue. The command must still read its reserved position through `webAssemblyCommandOrder` after the drain resets the next queue's counter.

After building the framework as above:

```sh
mkdir -p .build/wasm-order-check/Frameworks
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework .build/wasm-order-check/Frameworks/
cp Resources/commandDictionary.plist .build/wasm-order-check/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/wasm-order-check/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks tests/wasm-command-order.m -o .build/wasm-order-check/wasm-command-order
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/wasm-order-check/wasm-command-order"
```

Expected: exit 0 and `WASM command order after host drain: expected=1 actual=1`. Without the fix the command reads 0 and the test exits 1. A five-second alarm bounds a stalled wait. The fixture replaces the external WASM engine; command dispatch and waits use the real framework.
# Waiting for a command

`waitpid-idle.m` starts a 1.5 s command behind `ios_fork`, calls `ios_waitpid` and compares the process CPU time with the wall time of the wait. The wait must sleep: CPU time stays under a quarter of wall time. A polling wait burns about one core for the whole second and a half.

Build the framework as above, then compile and run it on an owned Simulator:

```sh
mkdir -p .build/waitpid-check/Frameworks
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework .build/waitpid-check/Frameworks/
cp Resources/commandDictionary.plist .build/waitpid-check/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/waitpid-check/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/waitpid-idle.m -o .build/waitpid-check/waitpid-idle
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/waitpid-check/waitpid-idle"
```

Expected: exit 0 and `ios_waitpid: wall=1.5s cpu=0.0s PASS`. With the polling wait: exit 1 and `FAIL`. The twenty-second alarm bounds a stalled wait.

# Waiting without spinning

`cleanup-wait.m` runs `hold | mid | skip` with `joinMainThread = false`: `hold` runs 2 s, `mid` ends after 300 ms while `hold` is the pipeline root, so `mid` waits for the root before it releases its pid. The test measures the process CPU over 3 s. Build it like `waitpid-idle.m`. Expected: exit 0 and `cleanup-wait: cpu=0.01s in 3 s PASS`. The wait used to loop on the session with `fflush` and used 1.7 s of CPU (exit 1, `FAIL`). The same change replaced the other busy loops: callers that start a command or change the directory sleep on a condition until no command is ending (`ios_cleanupWait`), and a command that ends waits for `pid_mtx` with `pthread_mutex_lock` instead of a `trylock` loop.

`cleanup-cancel.m` plays an ending command with `ios_cleanupBegin`/`ios_cleanupEnd`, starts a command that blocks in `chdir`, cancels its thread, ends the pretend command and runs one more command. Build it like `waitpid-idle.m`, with `-I .` for `ios_error.h`. Expected: exit 0 and `cleanup-cancel: PASS`. Without the cancellation guard in `ios_cleanupWait`: exit 124 and `FAIL, no end after 20 s`, because the cancelled command keeps `cleanup_mutex` locked.
# Concurrent forks

`concurrent-fork.m` starts eight threads that each run 400 short commands behind `ios_fork`, `ios_system` and `ios_waitpid`. A command that ends must not move `current_pid` under a thread that has just forked; if it does, the new command's slot stays at "not started" and its `ios_waitpid` never returns.

Build and run it like `waitpid-idle.m` (`-F` the framework directory, `tests/concurrent-fork.m`, `xcrun simctl spawn`). Expected: exit 0 and `concurrent-fork: 8 threads x 400 commands PASS`. Without the compare-and-swap in `ios_restoreParentPid`: exit 124 and `FAIL, N of 8 threads finished`, bounded by a two-minute alarm that prints the stacks of all threads before it exits (`hang-dump.h`, via `sample`).

# Concurrent getopt

`concurrent-getopt.m` runs two commands that parse options with `getopt` and print their first operand, from eight threads at once (300 rounds each, answers compared with the expected text). libc's `optind` and `optreset` are process-wide, so one command's parsing used to move another's and the second command skipped its operand (`(none)`).

Build it like `concurrent-fork.m`, with `-I .` for `ios_error.h`, and put an empty `commandDictionary.plist` (`<dict/>`) or `Resources/commandDictionary.plist` next to the binary, or `replaceCommand` reports `command not found`. Expected: exit 0 and `concurrent-getopt: 8 threads x 300 commands PASS`. With the shared `optind`: exit 1 and `FAIL, N of 2400 commands gave a wrong answer`.

`getopt-legacy.m` stands in for a framework built before this change: it does not include `ios_error.h` and reads `optind` and `optarg` after calling the exported `getopt` and `getopt_long`, and runs a `getopt_long` command three times through `ios_system` with no reset in between. Build it like `concurrent-getopt.m` and run it with `xcrun simctl spawn`. Expected: exit 0 and `getopt-legacy: PASS`. Without the shared reset in `run_function`: runs 2 and 3 of `legacyopt` print `FAIL`.
# ThreadSanitizer

Build ios_system with `xcodebuild ... ENABLE_THREAD_SANITIZER=YES`, link a test with `-fsanitize=thread`, copy `libclang_rt.tsan_iossim_dynamic.dylib` next to the frameworks and run it with `SIMCTL_CHILD_TSAN_OPTIONS=suppressions=tests/tsan.supp xcrun simctl spawn`. Expected with the suppressions: `concurrent-fork` exits 0 and prints no `WARNING: ThreadSanitizer`. Without the fixes for the cached `executeWebAssemblyCommands` lookup and the session's `global_errno`, it prints 3 to 4 reports per run.

`tsan.supp` hides the accesses inside the pid-allocation window: `ios_nextAvailablePid` returns with `pid_mtx` locked and `ios_storeThreadId` unlocks it on another thread, which TSan cannot follow, so it reports two threads that both hold the mutex. The `race:ios_currentPid` entry also hides the unlocked reads of `current_pid` against the plain writes in `ios_nextAvailablePid`; those races are not changed here.

`main-thread-winch.m` checks that `ios_setWindowSize` signals the command that is the main thread of its session. It starts a quick command with `pthread_create` slowed down by 100 ms (`main-thread-winch-slowcreate.c`, a dylib that interposes `pthread_create`), so the command has ended before its starter goes on, then starts a long command named `dash` with a `SIGWINCH` handler, resizes the window and expects the handler to run on that command's thread. Build the dylib with `-dynamiclib -o libslowcreate.dylib`, then the test like `concurrent-fork.m`, adding `-L <dir> -lslowcreate`. Expected: exit 0 and `main-thread-winch: PASS`. When a command that has ended stays recorded as the main thread, the stale id names a thread started after the command ended, that thread gets the signal, and the test prints `FAIL, SIGWINCH was handled on another thread`.

# Pid admission

`pid-admission.m` starts 200 threads that each run `ios_fork`, `ios_system("hold")` and `ios_waitpid`, with only 127 pids available. `hold` blocks until the test releases it, so while the table is full nothing ends. The callers beyond the limit must wait for a pid and then run. The test measures the CPU the 73 waiting callers use in one second, and fails above 0.5 s. A watchdog thread prints the stacks of all threads (`hang-dump.h`) and exits 124 when nothing has moved for 10 seconds.

Build it like `concurrent-fork.m`, with `-I .` for `ios_error.h` and a `commandDictionary.plist` next to the binary. Expected: exit 0 and `pid-admission: 200 commands over 127 pids, wall=3.1s PASS`, after a line with the CPU of the waiting callers 0.00s. When all pids are taken the caller used to loop on the pid table with `pid_mtx` held while the ending commands waited for `pid_mtx` to free a pid: exit 124, `0 of 200 commands finished`, the waiting callers use about 1 s of CPU in the window, and 72 of them wait in `pthread_mutex_lock`.

# Command thread creation failure

`thread-create-failure.m` dispatches a registered native command through `ios_system`. The external `thread-create-failure-hook.c` interposer makes exactly one OS `pthread_create` call return `EAGAIN`; the framework itself is not instrumented. With allocator scribbling enabled, cleanup must return status 126, preserve all three caller-owned streams and the caller's `SIGUSR1` handler, then run the next command with exact `NEXT\n` output. A ten-second alarm bounds a stalled wait.

After building the framework as above:

```sh
mkdir -p .build/thread-create-check/Frameworks
cp -R .build/owned-streams/Build/Products/Release-iphonesimulator/ios_system.framework .build/thread-create-check/Frameworks/
cp Resources/commandDictionary.plist .build/thread-create-check/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/thread-create-check/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/thread-create-failure.m -o .build/thread-create-check/thread-create-failure
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -Wall -Wextra -dynamiclib tests/thread-create-failure-hook.c -o .build/thread-create-check/thread-create-failure-hook.dylib
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$PWD/.build/thread-create-check/thread-create-failure-hook.dylib" SIMCTL_CHILD_MallocScribble=1 SIMCTL_CHILD_MallocPreScribble=1 xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/thread-create-check/thread-create-failure"
```

Expected: exit 0 and `thread creation failure: status=126; streams, signal and next output: PASS`. Set both `MallocScribble` and `MallocPreScribble`.

# Per-child exit status

`child-wait-status.m` starts two registered commands through `ios_fork` and `ios_system`. The first returns 7. The second waits for the first through `ios_waitpid`, then calls `ios_exit(23)`. The parent waits for the second and then the first through `ios_full_waitpid`; each wait must report that child's exit status. It also checks a missing command returns 127 and empty and NULL commands return 0.

From the repository root, build and run on an explicitly selected booted Simulator:

```sh
xcodebuild -project ios_system.xcodeproj -target ios_system -configuration Release -sdk iphonesimulator -jobs 2 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 CONFIGURATION_BUILD_DIR="$PWD/.build/child-status-sdk" OBJROOT="$PWD/.build/child-status-obj" build
mkdir -p .build/child-status/Frameworks
cp -R .build/child-status-sdk/ios_system.framework .build/child-status/Frameworks/
cp Resources/commandDictionary.plist .build/child-status/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/child-status/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/child-wait-status.m -o .build/child-status/child-status
codesign --force --sign - .build/child-status/Frameworks/ios_system.framework
codesign --force --sign - .build/child-status/child-status
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/child-status/child-status"
```

Expected: exit 0 and `child A expected=7 observed=7; child B expected=23 observed=23: PASS`, `missing command expected=127 observed=127` and `empty command expected=0 observed=0; NULL command expected=0 observed=0`. With shared session status, both children report 23 and the test exits 1. A ten-second alarm bounds a stalled wait. This fixture covers a normal return, `ios_exit` and commands that do not start; it does not qualify cancellation, thread-creation failure or PID reuse.

# Worker registry selection

`worker-registry-selection.sh` checks the public shell route in a disposable worker-enabled host. Put a `git` script that prints `DISPATCH_WRAPPER_SELECTED` first in the host's PATH, then run the test with the absolute zero-byte native Git marker as its argument. The bare command must select the wrapper; the absolute marker must print `git version ...`. The wrapper belongs only in a disposable test container. Set its HOME and working directory to that container before launching the test. Expected: exit 0 and `WORKER_REGISTRY_SELECTION_PASS`. Without preserving the resolved registry selection across worker dispatch, the absolute marker selects the wrapper again and the test exits 1.

# Spawned worker resource usage

`spawn-rusage.m` exercises the public `ios_posix_spawn`, `ios_wait4` and `ios_killpid` APIs against real isolated workers. Its CPU-bound awk child must return a successful wait status, available usage and positive user time; its killed sleep child must return exit 137 with unavailable usage. The snapshot is worker `RUSAGE_SELF`, including process startup, rather than command-only CPU time.

Build this fixture as a command framework with `-Dmain=spawn_rusage_main`, linking Foundation and the matching ios_system framework. In a disposable worker-enabled host, register `spawn-rusage` as `["SpawnRusageChecks.framework/SpawnRusageChecks", "spawn_rusage_main", "", "file"]` and provide its empty app/bin marker. Invoke the absolute marker with the test container HOME as its only argument, after setting HOME and cwd to that container. The host and every worker need the matching resource-usage broker protocol; a plain standalone Simulator process has no worker broker. No production test entry point is required.

The arm64 Simulator host with five workers on Xcode 27.1 exited 0 with `CPU child user time: 0.517716` and `spawn-rusage: CPU measured, killed child unavailable PASS`. The baseline fails compilation because it has no public `ios_wait4`. This does not qualify physical-device behavior.

# Detached spawned worker context

`spawn-context.m` uses `ios_posix_spawn`, `ios_wait4` and `ios_killpid` in a disposable worker-enabled host. It changes the parent cwd while a child sleeps, then verifies completion preserves the parent cwd. A second child receives SIGTERM; wait must return exit 143 while the parent command status stays unchanged.

Build/register it as a command framework with `-Dmain=spawn_context_main`, Foundation and the matching ios_system framework. Register `spawn-context` as `["SpawnContextChecks.framework/SpawnContextChecks", "spawn_context_main", "", "file"]`, provide its empty app/bin marker, and pass the disposable host HOME as its only argument. The baseline fails the cwd check; the fixed implementation must pass both checks.

`spawn-signal.m` checks cancellation and non-consuming readiness. It probes a real child, rejects group and unsupported signals, cancels it with SIGTERM, and requires a signaled `ios_full_waitpid` result. A child signaled after the completion barrier but before reap still reports normal exit 143. Reaping makes the PID ineligible for both operations. Build with `-Dmain=spawn_signal_main`, Foundation and ios_system; register `spawn-signal` as `["@rpath/SignalChecks.framework/SignalChecks", "spawn_signal_main", "", "no"]` in the disposable host and pass its HOME as the only argument.

# Registered worker images

`registered-worker-image.m` uses the public registry and worker-root API. Preflight must not start the entry, follow a relative path, admit an unloaded library or accept a missing symbol. The exact registry key launches the fixture with an unrelated `argv[0]`, an empty argument, spaces, quotes, a newline and literal shell syntax. A missing key returns `ENOENT` before entering a command; the registered command waits to normal exit 7. This exercises a single isolated worker root, not the app's broker or a guest WASI process.

Build and run the executable as for `window-size.m` above, using `-fobjc-arc -I . -Wl,-export_dynamic`. Use `registered-worker-image.m` as the input and put an empty `commandDictionary.plist` next to the executable (`plutil -create xml1`). Run the same binary against the prior framework for an absent-API exit 66, then against the candidate for `registered worker image lookup and launch: PASS` and exit 0.

Use the same build command with `registered-worker-exec.m` to test replacement on that thread. The fixture checks that a missing name or invalid stream leaves the current image intact. On success, the old entry returns before the new one runs. The new entry observes the original PID and thread, literal arguments, a fresh environment and the retained directory. The caller must receive exit status 17 and see the redirected stream close. The fixture prints `registered worker exec: PASS` on success.

Run the same executable again with the argument `command`. It enters through `ios_execv_async` and stages the replacement through `ios_stage_command_exec`. The worker-only API must reject the ordinary command, and neither image may report worker-root status. The replacement must still retain its PID and thread and return status 17. Expect `command exec: PASS` and exit 0.

# Spawned PID ownership

`spawn-pid-reuse.m` lets a real Dash worker exit 7, then rotates the public PID allocator before calling `ios_wait4`. The worker PID must not be allocated again until the waiter reads its exit status; a second wait must fail with `ECHILD`. The pre-fix runtime reports `unreaped worker PID: FAIL` with `reused=1` and `waited=-1`. After reaping, the test recycles the PID, registers an ordinary thread and sends SIGINT through `ios_killpid`. The signal handler must run without cancelling the ordinary thread. The thread explicitly unblocks SIGINT because the host may pass a blocked mask.

Run the same command with `exhaust` to fill the worker PID range with completed, unreaped workers. An ordinary `ios_fork` must still allocate a command slot while the worker range is saturated. Saturated worker spawn returns `EAGAIN` before broker admission: both a valid and an invalid worker cwd get the same error, and a rejected command cannot create its marker. After one reap, a broker rejection must release the only free slot so the next valid spawn can use it. Ordinary allocation must work again after the remaining reap calls. Run with `full-wait` to verify the public `ios_full_waitpid` path used by stock SSH consumes status and releases the reservation: a later `ios_wait4` returns `ECHILD`. Run with `full-wait-flags` to check that standard stop and continue flags remain accepted for a termination-only worker, while an unknown flag returns `EINVAL` without consuming the child.

`spawn-registration.m` uses an external `pthread_create` scheduling interposer (`spawn-thread-start-hook.c`) to complete an older public PID immediately before a strict child thread starts. Expected: the returned child is registered, bounded WNOHANG polling returns that child and status 0. It also checks that the older PID completed, so an inactive interposer cannot produce a pass. A second run with argument `fail` makes that OS call return EAGAIN and verifies the reserved child slot is released. These guard registration and error cleanup against changes to the global current PID. The hook changes the OS scheduling boundary; ios_system is not instrumented.

Build/register these as PidReuseChecks.framework/pid_reuse_main and SpawnRegistrationChecks.framework/spawn_registration_main, with command markers pid-reuse and spawn-registration. Each takes the disposable host HOME. Build the hook as a Simulator dylib linked to the matching ios_system framework and insert it only for the registration test using SIMCTL_CHILD_DYLD_INSERT_LIBRARIES when launching the disposable host. Keep the interposer out of production builds. The cwd check in spawn-context also covers the cwd-free PID release.

`worker-nested-environment.m` registers a parent command (nested_environment_main) and payload (nested_environment_payload_main) in a disposable host; register the payload in workers too. The parent invokes ios_system without ios_fork, with the payload admitted by ASHELL_WORKER_COMMANDS and a custom environment value. Expected: the payload runs in another process, sees the value and exits 0. This guards environment lookup for an unforked command whose parameter PID is -1. No production entry point or internal mock is required.

`worker-pipeline-signal.m` checks a real worker producer piped into an ordinary command thread under one reserved PID. The external `pipeline-thread-start-hook.c` delays the first OS thread until both stages have captured that reservation, then lets the consumer register first. After the producer exits, SIGINT must reach the consumer's handler and let it return normally. The fixture asserts the producer used another process. A stale worker flag cancels the consumer instead. Register `pipeline-signal`, `pipeline-signal-producer` and `pipeline-signal-consumer` from PipelineSignalChecks.framework, exporting `pipeline_signal_main` (compile with `-Dmain=pipeline_signal_main`), `pipeline_signal_producer` and `pipeline_signal_consumer`. Register the producer in the worker bundles too. The hook controls OS scheduling only and is excluded from production builds.

For both scheduling hooks, compile against the matching Simulator framework and launch only the disposable host with the hook inserted:

```sh
xcrun --sdk iphonesimulator clang -target arm64-apple-ios26.0-simulator -dynamiclib -fblocks -F "$FRAMEWORK_DIR" -framework ios_system tests/spawn-thread-start-hook.c -o "$FIXTURE_APP/Frameworks/SpawnThreadHook.dylib"
codesign --force --sign - "$FIXTURE_APP/Frameworks/SpawnThreadHook.dylib"
codesign --force --sign - --preserve-metadata=entitlements "$FIXTURE_APP"
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$INSTALLED_APP/Frameworks/SpawnThreadHook.dylib" xcrun simctl launch "$SIMULATOR_UDID" "$FIXTURE_BUNDLE_ID"
```

Use the host's command entry point to run `spawn-registration <disposable-home>` and `spawn-registration <disposable-home> fail`. For the pipeline check compile `pipeline-thread-start-hook.c` the same way into its own `PipelineThreadHook.dylib`, insert that dylib instead of `SpawnThreadHook.dylib`, and run `pipeline-signal`. Resolve `INSTALLED_APP` with `simctl get_app_container` after installation; the source build directory is not the installed path. A passing registration run reports `completed=1 registered=1` and status 0. The injected failure reports EAGAIN with `child=-1 released=1`. A passing pipeline reports `signal=1 returned=1 isolated=1 ordered=1`. The ordering assertion prevents a pass when the OS hook does not match.

# Command stream ownership

`command-streams.m` runs real command implementations through `ios_system` with caller-owned stdin, stdout and stderr registered through the public ownership API. Its stdin is a pipe containing `one two\nthree\n`. It asserts the command status, exact stdout and all three streams remaining usable for caller cleanup. It uses no command stubs. Build `text` and `files` with the same pinned source revision as the runtime, copy those frameworks plus `ios_system.framework` into the test executable's `Frameworks` directory, and copy `Resources/commandDictionary.plist` next to the executable. Compile using the command above with `tests/command-streams.m`; include both `-I .` and `-I ios_system`.

Run each command in a fresh process on the owned Simulator. The expected argument must contain the final newline:

```sh
expected='      14
'
xcrun simctl spawn "$SIMULATOR_UDID" "$CHECK/command-streams" 'wc -c' "$expected"
```

Use `--wait` to check the status returned by `ios_full_waitpid` after a logical fork. A direct thread exit in `tr` used to leave status 130 even when the translated bytes were correct.

```sh
xcrun simctl spawn "$SIMULATOR_UDID" "$CHECK/command-streams" --wait 'tr o X' $'Xne twX\nthree\n'
xcrun simctl spawn "$SIMULATOR_UDID" "$CHECK/command-streams" --wait 'tr -d o' $'ne tw\nthree\n'
xcrun simctl spawn "$SIMULATOR_UDID" "$CHECK/command-streams" --wait 'tr' '' 1
```

For `expr`, also copy `ssh_agent.framework` and its matching `openssl.framework` to the probe's `Frameworks` directory. Check both numeric and string output. Autoconf uses the string case to detect the object file suffix.

```sh
xcrun simctl spawn "$SIMULATOR_UDID" "$CHECK/command-streams" 'expr 4 + 3' $'7\n'
xcrun simctl spawn "$SIMULATOR_UDID" "$CHECK/command-streams" "expr conftest.o : '.*\.\(.*\)'" $'o\n'
```

Also run `wc -l` expecting `       2\n`, `wc -w` expecting `       3\n`, `wc -m` expecting `      14\n`, and `wc` expecting `       2       3      14\n`. Run `grep three`, `egrep three` and `fgrep three` expecting `three\n`; `cksum` expects `112545809 14\n`, and `sum` expects `63079 1\n`. Those checksum literals were independently obtained from the macOS stock commands, not calculated by the implementation under test.

For the `gzip` output-open error, create a disposable input whose basename has 253 ASCII characters. Its `.gz` output exceeds the filesystem's 255-byte basename limit. Pass `"gzip /absolute/path/to/input"`, an empty expected output argument, and expected status `1` as the optional third argument. The command must fail while retaining all three caller streams and leaving the input intact. Remove the disposable input afterwards. Before the fixes, `wc`, `grep`, `cksum`/`sum` and the `gzip` error case leave only two caller descriptors open; after the fixes all cases exit 0 and print `PASS`. The worker-level pipeline regression in `worker-pipeline.sh` independently checks completion and data transfer for gzip/wc workers.

# Direct command interruption

`direct-cancellation.m` registers a native command through the public command catalog, starts it with `ios_system`, interrupts its virtual PID with `ios_interruptpid` and waits for completion. The embedding host ignores process SIGINT; that disposition must not prevent targeted command cancellation. The interrupted command returns 130 and a following completed command returns its own status 7. Interrupting the completed PID returns `ESRCH`. A separate command installs a SIGINT handler and receives the signal through unchanged `ios_killpid(pid, SIGINT)`; its handler runs and it returns its chosen status 23. This covers direct threads; worker-proxy cancellation needs its separate consumer. The a-Shell application companion's `tests/host-cancellation.m` covers host cancellation.

```sh
mkdir -p .build/direct-cancellation/Frameworks .build/direct-cancellation/bin
cp -R FRAMEWORK_BUILD/ios_system.framework .build/direct-cancellation/Frameworks/
plutil -create xml1 .build/direct-cancellation/commandDictionary.plist
plutil -insert direct-cancel -json '["SELF","direct_cancel_main","","none"]' .build/direct-cancellation/commandDictionary.plist
touch .build/direct-cancellation/bin/direct-cancel
chmod 755 .build/direct-cancellation/bin/direct-cancel
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -fobjc-arc -Wall -Wextra -Werror -I ios_system -F .build/direct-cancellation/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -I . -Wl,-export_dynamic tests/direct-cancellation.m -o .build/direct-cancellation/check
codesign --force --sign - .build/direct-cancellation/Frameworks/ios_system.framework
codesign --force --sign - .build/direct-cancellation/check
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/direct-cancellation/check" "$PWD/.build/direct-cancellation/bin"
```

The process has an eight-second bound. Success exits 0 and prints `direct interrupt result=0 status=130 following=7 PASS`. Delivering an ignored process signal alone would let the first command complete normally with status 7. The separate handler case requires `handler delivery result=0 handled=1 status=23 PASS`.

# Redirected alias

`alias-redirection.m` defines an alias for a registered command with two arguments, then runs the alias with stdout and stderr redirected to files. The command must receive both arguments and return 7, and each file must hold exactly the line written to it. The expanded command is always a new allocation, and whether the stale bound is exceeded depends on where malloc places it. The alias pads its arguments with 2048 spaces: without the padding the test passed before the fix, with it the abort reproduced in three runs out of three.

From the repository root, build and run on an explicitly selected booted Simulator:

```sh
xcodebuild -project ios_system.xcodeproj -target ios_system -configuration Release -sdk iphonesimulator -jobs 2 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 CONFIGURATION_BUILD_DIR="$PWD/.build/alias-redirection-sdk" OBJROOT="$PWD/.build/alias-redirection-obj" build
mkdir -p .build/alias-redirection/Frameworks .build/alias-redirection/results
cp -R .build/alias-redirection-sdk/ios_system.framework .build/alias-redirection/Frameworks/
cp Resources/commandDictionary.plist .build/alias-redirection/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -I ios_system -F .build/alias-redirection/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/alias-redirection.m -o .build/alias-redirection/alias-redirection
codesign --force --sign - .build/alias-redirection/Frameworks/ios_system.framework
codesign --force --sign - .build/alias-redirection/alias-redirection
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/alias-redirection/alias-redirection" "$PWD/.build/alias-redirection/results"
```

Expected: exit 0 and `redirected alias: status=7 stdout=exact stderr=exact PASS`. Before the fix, the bound checked by `assert(endFile <= maxPointer)` still pointed at the end of the freed original command, and the run aborted with signal 6.
# Captured less output

`less-capture.m` runs the bundled `less` through the public session API with native terminal detection and non-terminal output. It requires status zero and exactly the input bytes, for a file and a pipe, twice in the same process. The unpatched command appends an escape sequence that moves the cursor to the last screen row. The ten-second watchdog exits 124 on a hang.

Build the runtime, command framework and fixture for arm64 Simulator with Xcode 27:

```sh
xcodebuild -project ios_system.xcodeproj -target ios_system -configuration Release -sdk iphonesimulator -jobs 4 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 CONFIGURATION_BUILD_DIR="$PWD/.build/less-capture/products" OBJROOT="$PWD/.build/less-capture/obj" build
xcodebuild -project ios_system.xcodeproj -target files -configuration Release -sdk iphonesimulator -jobs 4 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 "FRAMEWORK_SEARCH_PATHS=$PWD/.build/less-capture/products \$(inherited)" CONFIGURATION_BUILD_DIR="$PWD/.build/less-capture/products" OBJROOT="$PWD/.build/less-capture/obj" build
mkdir -p .build/less-capture/probe/Frameworks
cp -R .build/less-capture/products/ios_system.framework .build/less-capture/products/files.framework .build/less-capture/probe/Frameworks/
plutil -create xml1 .build/less-capture/probe/commandDictionary.plist
plutil -insert less -json '["files.framework/files","less_main","","no"]' .build/less-capture/probe/commandDictionary.plist
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -I ios_system -F .build/less-capture/probe/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks tests/less-capture.m -o .build/less-capture/probe/less-capture
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/less-capture/probe/less-capture"
```

A passing run prints four `LESS_CAPTURE` lines with status 0, 17 bytes and `PASS`, then exits 0.

# Stock SSH host-key confirmation

`stock-ssh-confirm.py` builds `stock-ssh-confirm.m`, registers the real Stock SSH framework and invokes `ssh` through the public ios_system command API on an arm64 iOS Simulator. The test generates throwaway keys and starts macOS's `/usr/sbin/sshd` (OpenSSH 9.8 or later) as the current user on a temporary loopback port. It does not enable Remote Login or use `sudo`. The probe uses virtual terminal streams and requires opening `/dev/tty` to fail with `ENXIO`. The isolated server disables per-source penalties so deliberate refusals do not throttle subsequent cases.

Use a booted Simulator's UUID and the matching arm64 Simulator frameworks. `RUNTIME_FRAMEWORKS` is the input directory containing `ios_system.framework` and `openssl.framework` passed to the [Stock SSH recipe](../ssh-stock/README.md). `BUILD_OUTPUT` is that recipe's output directory. Run the same command with each revision's framework inputs and output:

```sh
uv run tests/stock-ssh-confirm.py "$SIMULATOR_UDID" "$RUNTIME_FRAMEWORKS" "$BUILD_OUTPUT/sdk"
```

On the unpatched code, the first login returns 255 without prompting and the test exits 1. A passing test prints `STOCK_SSH_CONFIRMATION_PASS`. It checks first-use confirmation, the persisted key and a prompt-free reconnect. With stdout redirected, the prompt still appears on stderr and the remote output goes to the file. The exact fingerprint is accepted; a wrong fingerprint prompts again and fails at EOF. `no`, an incomplete reply, NUL input, redirected stdin, forced askpass with an unavailable helper, batch mode, strict checking and a changed key all leave Stock trust unchanged. The legacy `known_hosts` must stay byte-identical in every case.

The same test logs in to the already-trusted host with a passphrase-protected key. With the host-key fix alone, `encrypted-identity` has status 255 and no prompt. With the secret prompt fix it has status 0, the prompt appears on stderr, and neither stream contains the passphrase. It also tries two encrypted identities with a control character or an oversized answer to the first prompt. The invalid line contains a suffix that would unlock the second identity if the second prompt read it; the expected result is 255 with no login. EOF after an incomplete answer, file input, and forced askpass with a missing helper also fail without authenticating.

For password retry, start a disposable sshd bound to loopback with PAM, `PasswordAuthentication yes` and `KbdInteractiveAuthentication yes`, for example in a local container with a test-only user. In a private fixture directory, put the test user's password on one line in `password` and put the port, user, and independently pinned `UserKnownHostsFile` in an SSH `config` entry named `password-fixture`. The server must allow `echo STOCK_SSH_CONFIRM_FIXTURE_OK`. Append `--password-fixture "$PASSWORD_FIXTURE"` to the command above. The test sends a wrong password before the correct one and requires two prompts, exit 0, and the exact remote marker for CRLF, split CRLF, and CR-only input with the `password` method, and for keyboard-interactive. To check an expired password, add a second user whose password must change at next login (`chage -d 0`), a `config` entry `expired-fixture` for that user, and its current and new passwords in `expired-password` and `expired-new-password`. The test answers the four PAM prompts and requires exit 0 and the marker. That changes the password, so reset the user before the next run. Never use the Mac account password. A phone run is still required to check the app's keyboard routing.

`stock-ssh-worker-tty.m` checks the flag sent to the worker broker for foreground SSH with or without stdout redirection, piped stdin and file stdin. Real extension admission is covered by the a-Shell mini app test: with the matching runtime and Stock client installed, check that `ssh ... > out.txt` displays the prompt and a foreground reply saves the key and sends remote output to `out.txt`. `echo yes | ssh ...` and `ssh ... < yes.txt` must fail without a prompt or a trust write. Use a fresh disposable `SSH_HOME` for each case.

# Stock SSH ProxyJump

`stock-ssh-proxy-jump.py` runs Stock `ssh` with `-J` and `ProxyCommand` in a worker-enabled a-Shell host on an arm64 iOS Simulator. The proxy needs real extension workers, so a standalone `simctl spawn` probe cannot run it. Install the host app with the matching runtime and the Stock SSH framework under test, boot the Simulator, then run:

```sh
uv run tests/stock-ssh-proxy-jump.py "$SIMULATOR_UDID" "$APP_BUNDLE_ID"
```

The test generates throwaway keys and starts four macOS `/usr/sbin/sshd` processes (OpenSSH 9.8 or later) as the current user on temporary loopback ports: three hops that only forward to the fixture ports and a target that prints `STOCK_SSH_JUMP_FIXTURE_OK`. It writes a fresh case directory under the app's Documents, replaces `.profile` with the test commands, launches the app, and restores `.profile` and removes the case directory afterwards. The config has no `ConnectTimeout`. One, two and three hops, a `ProxyCommand` with `-W`, and a hop after a failure must log in. A hop that refuses the forward must fail with `stdio forwarding failed` within 10 seconds. Three hops need four workers. A passing run prints `STOCK_SSH_PROXY_JUMP_PASS`. Before the spawn adapter, every case fails with `fork failed: Operation not supported`. With the adapter but without closing channel descriptors on exit, the failed hop never ends and the test times out.

To also test password authentication on both the hop and the target, pass `--password-fixture DIR`. Use a dedicated Simulator with a focused a-Shell terminal, the keyboard introduction dismissed, and AXe on the Mac's `PATH`. The disposable fixture directory contains `config`, `known_hosts` and two files named `password-hop` and `password-target`, each containing one distinct random alphanumeric test password of at least 12 characters. In `config`, use the same names for the host aliases and their `HostKeyAlias` values, configure `UserKnownHostsFile "@FIXTURE@/known_hosts"`, and set `StrictHostKeyChecking yes`, `PreferredAuthentications password` and `NumberOfPasswordPrompts 1`. Both servers must offer only password authentication. Only the hop needs to be reachable from the Simulator; it must permit forwarding to the target's address and port as seen by the hop. The target must allow `echo STOCK_SSH_JUMP_FIXTURE_OK`. The test sends each answer in prompt order, checks that neither appears in the output streams, and requires the marker and SSH exit 0. A custom `ProxyCommand` using the same password-only hop must fail authentication without prompting. To also test `-J password-hop,password-hop2 password-target`, add `password-hop2` to the fixture with a third distinct password and matching SSH and host key aliases. Allow the first hop to forward to the second hop and the second hop to forward to the target. The chained row requires all three prompts in order and the same marker, status and no-echo checks. Use only disposable credentials, never passwords for existing accounts.

To also test first contact, add the unencrypted throwaway private key `first-contact-identity` and these aliases to the same fixture: `first-contact-hop` (public-key authentication, `IdentityFile "@FIXTURE@/first-contact-identity"`) and `first-contact-target` (password authentication, answer in `first-contact-target`). Use their names as `HostKeyAlias` values, `StrictHostKeyChecking ask`, `HashKnownHosts no`, `GlobalKnownHostsFile /dev/null`, and `UserKnownHostsFile "@FIXTURE@/known_hosts"`. Put the independently verified keys for both aliases in the fixture's `known_hosts`; the driver starts the app-side file empty and uses the fixture keys only to verify the prompts and saved entries. The key-authenticated hop must allow forwarding to the target. The driver confirms the hop and target fingerprints in order, then supplies the target password. It requires both keys to be saved, exit 0, the remote marker, and no password in captured output.

# Stock sftp local commands

`stock-sftp-shell-escape.py` runs Stock `sftp` local commands (`!command` and a bare `!`) in a worker-enabled a-Shell host on an arm64 iOS Simulator, with the same setup as the ProxyJump test:

```sh
uv run tests/stock-sftp-shell-escape.py "$SIMULATOR_UDID" "$APP_BUNDLE_ID"
```

The test starts one macOS `/usr/sbin/sshd` with `internal-sftp` on a temporary loopback port and runs `sftp -b` from the app's `.profile`. `!echo` and `!ls` must print their output, batch `!cat` must return on EOF without waiting for terminal input, `!cat < file` must print the supplied file, a missing command must produce `Shell exited with status N`, a bare `!` must report `Interactive local shell is not available`, and a following `pwd` must reach the server. It then sets the app's `worker_limit` to 2, which `sftp` and its `ssh` use up, and checks that `!echo` reports `all shell workers are in use` and that `sftp` continues. The previous `worker_limit` is restored. A passing run prints `STOCK_SFTP_SHELL_ESCAPE_PASS`. Before the change, `sftp` prints `Couldn't fork: Operation not supported` and never exits, so both cases time out.

Use `--controls` with AXe installed to test the paired a-Shell worker protocol on the same fixture. The driver verifies that a local `sleep` has started before Ctrl-C and that `cat` opens its output before supplying a line and pressing Ctrl-D. After each key the same SFTP connection must answer `pwd`. Ctrl-D must preserve exact input bytes with or without a final newline, and an immediately typed `pwd` must stay with SFTP rather than reaching `cat`. Ctrl-C must report status 130. The idle cases check that both keys still return to the local a-Shell prompt when no escape is active. The driver reads these results from files rather than screenshots.

# Worker crash handler

`crash-handler.m` runs the registered command `crash-handler shell VARIANT` through `ios_fork`, `ios_system` and `ios_waitpid`. That command plays the shell: it runs `crash-handler VARIANT` as a child, waits for it, then prints `status=N` and `alive`. `fault` dereferences NULL on the child's command thread; `thread` does it on a thread the child creates and joins; `stdio` faults inside `fprintf` to the stdout it shares with the shell, holding that stream's lock; `nullout` sets `thread_stdout` to NULL before it faults; `badstream` sets `thread_stdin` to an invalid pointer, so ending the command faults again; `pipe` raises SIGPIPE twice, then dereferences NULL. `--worker` sets `ASHELL_WORKER_PID`, as a-Shell shell workers do. The host prints the command's stdout and stderr; exit 124 means the shell never got control back.

Build it like `signal-handlers.m`, with `-I .` for `ios_spawn.h`, the command built from `tests/crash-handler-command.c` as `@rpath/CrashHandler.framework/CrashHandler`, and `crash-handler` → `["@rpath/CrashHandler.framework/CrashHandler","crash_handler_main","","none"]` in `commandDictionary.plist`. Run each row with `xcrun simctl spawn "$SIMULATOR_UDID" .build/crash-handler/crash-handler [--worker] fault|thread|stdio|nullout|badstream|pipe`.

Expected:

- `fault` and `thread` (the app process): unchanged, `status=1` with `segmentation fault`, and `status=0` (the thread fault is swallowed). `stdio`, `nullout`, `badstream` and `pipe` still exit 124 there: the app process keeps its old handler.
- `--worker fault`: `status=139`, `alive`, exit 0. Before the fix the shell got `status=1`.
- `--worker thread`: the process dies by SIGSEGV (`simctl spawn` exits 139) and a `crash-handler-*.ips` in `~/Library/Logs/DiagnosticReports` shows the triggered thread in `fault`. Before the fix the fault was swallowed and the shell got `status=0`.
- `--worker nullout`: `status=139`, `alive`, exit 0. Before the fix, ending the command faulted on the NULL stream inside the handler, where SIGSEGV is blocked, and the thread hung (exit 124). This models the `man ls` hang with a read-only `$HOME/tmp`.
- `--worker badstream`: the second fault crashes the process (`simctl spawn` exits 139, the crash report's triggered thread is in `funlockfile`) instead of hanging (exit 124).
- `--worker stdio`: `status=139`, `alive`, exit 0. Before the fix the dead command kept the stream locked, the shell never got control back and the host exited 124 on its alarm.
- `--worker pipe`: one `pipe error`, then `segmentation fault`, `status=139`, `alive`, exit 0. Before the fix the SIGPIPE used up the handler's only call, so the handler returned on the SIGSEGV without ending the command and the host exited 124 on its alarm.
# mandoc pager in a worker

`mandoc-worker-pager.sh` runs `man ls` with a pager in a tmux pane of an installed a-Shell mini on an arm64 iOS Simulator. A pane runs in a shell worker extension, whose `HOME` is the app's container and whose `TMPDIR` is the extension's `NSTemporaryDirectory()`: its own `tmp` on a device, the Simulator's shared `data/tmp` on a Simulator. On a device the worker cannot write the app's `$HOME/tmp`; the Simulator does not enforce that, so the test makes the app's `tmp` read-only for the run and restores it afterwards. The test stops a-Shell mini on that Simulator before it starts and again when it finishes. Install the app with the mandoc framework under test, with the worker extensions signed for the app group (tmux needs it), boot the Simulator, then run:

```sh
bash tests/mandoc-worker-pager.sh "$SIMULATOR_UDID"
```

The test replaces `.profile` for one launch and works in a new `Documents/mandoc-worker-pager-XXXXXX` directory; afterwards it restores `.profile` and the mode of `tmp` and removes that directory. It refuses a `.profile` that is a symlink. Do not run two copies against the same app. A passing run prints `status=0` and `MANDOC_WORKER_PAGER_PASS`; it requires the LS(1) page, a pager file in the `TMPDIR` the worker reports, and a clean restore. The published Auxiliary mandoc writes the pager files to `$HOME/tmp`, does not check `tag_init()` for failure and prints `segmentation fault`; with the recipe before this change `man` prints `cannot create pager temporary files` and exits with status 6. Both print `MANDOC_WORKER_PAGER_FAIL`.
# WebAssembly command detection

`command-sniff.m` puts a 64 MB WebAssembly file without a `.wasm` suffix in `PATH` and runs it through `ios_system`, once by name (`direct`) and once from a `#! bigtool` script (`shebang`). A test `wasm` command records the module path it receives. The test passes when that path is the module and the process's peak physical footprint grows by less than 16 MB. In a-Shell, commands run in shell worker extensions with a memory limit of about 35 MB, so reading a large module there to find its signature kills the worker.

Build the framework as above, then compile and run each case on an owned Simulator, in a directory that does not exist yet:

```sh
mkdir -p .build/command-sniff/Frameworks
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework .build/command-sniff/Frameworks/
cp Resources/commandDictionary.plist .build/command-sniff/
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Werror -I ios_system -I . -F .build/command-sniff/Frameworks -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks -Wl,-export_dynamic tests/command-sniff.m -o .build/command-sniff/command-sniff
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/command-sniff/command-sniff" direct "$PWD/.build/command-sniff/run-direct"
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/command-sniff/command-sniff" shebang "$PWD/.build/command-sniff/run-shebang"
```

Each case exits 0 and prints `PASS` with a peak growth of a few hundred KB. Before the bounded read, both cases print `FAIL` with a growth of about 192 MB: the whole file, plus its conversion to a string. Delete the run directories afterwards; each holds the 64 MB module.

The `short` case puts files of 0 to 3 bytes, files whose first line is 1 or 2 bytes starting with a NUL byte (`\0a\nsm`, `\0\nasm`), a 4-byte file `\0éa` that decodes to 3 characters, scripts `#! nulcut` and `#! nulutf8`, and a 4-byte `\0asm` file in `PATH` and runs each by name, scripts first:

```sh
xcrun simctl spawn "$SIMULATOR_UDID" "$PWD/.build/command-sniff/command-sniff" short "$PWD/.build/command-sniff/run-short"
```

It exits 0 when only the 4-byte `\0asm` file reaches the `wasm` command. Files under 4 bytes never reach detection because `isRealCommand` requires a 4-byte read. The two scripts run first, so their interpreter lookup in `beforeScriptCommandName` is checked before `ios_system` sees the same files by name. If a detection site reads the signature as a 3-character substring of the decoded text, `script` (in `beforeScriptCommandName`) or `nulcut` (in `ios_system`) ends the process with `NSInvalidArgumentException: Range {1, 3} out of bounds; string length 2`. With a byte-length check alone, `utf8script` ends it with `string length 3`, because the 4 bytes of `\0éa` decode to 3 characters.

# Host admission

Build `host-admission.m` as a standalone consumer linked to Foundation and ios_system with the matching command dictionary next to the executable. Run it without a host broker. The worker uses a catalogue whose interpreter framework is absent. Both the alias and the explicit interpreter must report that host execution is required and return 125. A registered command selected for a separate tmux worker must also return 125 when the worker broker is absent. The probe checks for the admission diagnostics and rejects a "Failed loading" message. It exits 0 on success and has a five-second alarm.

Build `pane-relay.m` the same way, adding `-Wl,-export_dynamic` so ios_system can find its broker callbacks. The host accepts a forwarded `wasmkit` command and returns 17. The worker accepts `pane-tool`, closes its socket and reports a broken connection. The test expects status 125, a diagnostic naming the command and a successful subsequent host command. It also checks that accepting or refusing `nnn.wasm` leaves the original terminal mode intact. The test exits 0 on success and has a ten-second alarm.

# Pane routing after command lookup

Run the host-admission and pane-relay probes above. A listed Python command must reach host admission even though it has no Wasm argument. Dash can discover a configured bare launcher when the worker cannot list the host directory. The same launcher must also reach the host after expanding a visible script's shebang in ~/Library/bin. The relay checks the interpreter, script path and argument through ios_execv. A same-named script outside that directory must not trigger forwarding. The wasm3 fixture returns 31 locally and 17 on the host. A dangling symlink, a directory and a link to a 10 MiB module must reach the host. A link to a module one byte smaller stays in the worker.

# Pipeline command environment

`pipeline-environment.m` starts two commands through `ios_execv_async` with different values for the same variable. The reader inspects its environment while the writer is running. It uses `ios_commandEnvironment` when available and the old `environmentVariables(ios_currentPid())` lookup on the base framework. The probe also compares each command's `ios_commandPid()` with the PID reserved for it by `ios_fork()`. The old `ios_currentPid()` lookup can return the writer's PID to both commands. The probe exits 0 only if the reader retains its environment and each command reports its own PID.

Build the framework as in "Session window size" and run the same probe against both versions.

```sh
dir="$PWD/.build/pipeline-environment"
mkdir -p "$dir/Frameworks"
cp -R .build/window-size/Release-iphonesimulator/ios_system.framework "$dir/Frameworks/"
plutil -create xml1 "$dir/commandDictionary.plist"
plutil -insert env-reader -json '["MAIN","environment_reader","","none"]' "$dir/commandDictionary.plist"
plutil -insert env-writer -json '["MAIN","environment_writer","","none"]' "$dir/commandDictionary.plist"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -Wall -Wextra -Werror -fobjc-arc -Wl,-export_dynamic -I . -I ios_system -F "$dir/Frameworks" -framework ios_system -framework Foundation -Wl,-rpath,@executable_path/Frameworks tests/pipeline-environment.m -o "$dir/probe"
xcrun simctl spawn "$SIMULATOR_UDID" "$dir/probe"
```

# Spawned worker disconnect

Run the pane-relay probe above. Its broker closes the connection and waits until the caller has reused the command name after `ios_posix_spawn`. The probe checks that `ios_wait4` reports exit status 125 and stderr still names `spawned-editor`. On the old framework, the proxy dereferences a null argument vector and the process dies with SIGSEGV.

# Command replacement across images

With a booted Simulator selected in `SIMULATOR_UDID`, run `bash tests/exec-images.sh "$PWD/.build/ios_system/ios_system.xcframework/ios-arm64_x86_64-simulator"` after `swift run --package-path xcfs build ios_system`. The two fixture frameworks exercise replacement from a framework into MAIN and into a second framework named by a relative catalog entry. The first image's SIGUSR1 handler must survive while another command still uses it and disappear after the last command leaves. A sibling that claims the current PID between staging and dispatch must prevent the replacement from entering. Once the handoff commits, the running command retains its own PID through `ios_commandPid()` even if a sibling takes the global current PID.

# POSIX shell dispatch

Include an empty `bin/sh` file in the test bundle to match the executable placeholder that Autoconf finds on PATH. The registered shell test first disables all Dash copies and expects a refusal. It then runs eight nested shells with only two copies available.

`shell-dispatch.m` uses `ios_execv`, `ios_system`, and `ios_full_waitpid` to check exit 23 and exact stdout for shell scripts, `-ec` with positional arguments, and the worker command line emitted for Samurai's `{"/bin/sh", "-c", command, NULL}`. It checks literal argument bytes, a redirected file in the inherited cwd, and the different lookup rules for bare `sh` and canonical `/bin/sh`. The shell exec checks compare its synchronous return to the exit status reported by wait. With the optional worker selectors enabled, `ios_execv` keeps the supplied `argv[0]` as `$0` and reads and writes exact bytes through stdin and stderr staged with `ios_dup2`.

Compile like `child-wait-status.m` with both `-I .` and `-I ios_system`. Run with the absolute path to a fresh writable fixture directory. The app or test bundle must register `dash` and embed the Dash framework and its interpreter copies, as a-Shell does. The fixture writes `shell script`, `recipe output`, `path-shadow/sh`, and test profiles under `isolated-home` in that directory. It verifies that a script found in PATH skips the test login profile even when the original exec name begins with a hyphen. When using desktop Dash as the external interpreter in a host harness, deny reads of the desktop's system profile with `sandbox-exec -p '(version 1) (allow default) (deny file-read* (literal "/etc/profile") (literal "/private/etc/profile"))'`. A pass exits 0 and prints a PASS line for each invocation. The Samurai row checks command parsing at the worker's `ios_system` entry. The full Samurai build also needs the app's POSIX worker broker and spawn file actions.

For the full Make and Autoconf acceptance, run the archived a-Shell `tests/make-configure` fixture at `784330e6`, following that fixture's README. Its inputs require GNU Autoconf on the host. The app supplies Make, Dash and the configured text commands.
