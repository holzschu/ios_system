#!/bin/bash
# Exercise the real ios_system dispatcher and sed in a single macOS process.
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -r "$dir"' EXIT
cp Resources/{commandDictionary,extraCommandsDictionary}.plist "$dir/"
# This host target has no UIKit. Fail if the test reaches any UI operation.
mkdir "$dir/UIKit"
cat > "$dir/UIKit/UIKit.h" <<'HEADER'
#import <Foundation/Foundation.h>
@interface UIPasteboard : NSObject
+ (instancetype)generalPasteboard;
@property(copy) NSString *string;
@property(readonly) BOOL hasStrings;
@property(readonly) BOOL hasURLs;
@property(readonly) NSURL *URL;
@end
HEADER
cat > "$dir/ui.m" <<'SOURCE'
#import <UIKit/UIKit.h>
@implementation UIPasteboard
@dynamic string, hasStrings, hasURLs, URL;
+ (instancetype)generalPasteboard { abort(); }
@end
void display_alert(NSString *title, NSString *message) { abort(); }
SOURCE
xcrun --sdk macosx clang -g -O0 -fsanitize=address -fobjc-arc -include stdlib.h \
  -Wno-int-conversion -I "$dir" -I . -I ios_system -Wl,-export_dynamic \
  -framework Foundation tests/sed-reentry.m "$dir/ui.m" ios_system.m libc_replacement.c \
  getopt.c getopt_long.c text_cmds/sed/{compile,main,misc,process}.c -o "$dir/check"
# Make the producer write more than the pipe can buffer, so both sed stages
# must run while the other stage is still live.
awk 'BEGIN { for (i = 1; i <= 4096; i += 2) print "before\nline $LINENO, again $LINENO." }' > "$dir/input"
awk 'BEGIN { for (i = 2; i <= 4096; i += 2) printf "before\nline %d, again %d.\n", i, i }' > "$dir/expected"
(
  cd "$dir"
  printf 'first\nsecond\n' > sample
  status=0
  ./check "$@" 2>diagnostics || status=$?
  if [ -s diagnostics ]; then
    cat diagnostics >&2
    exit 1
  fi
  exit "$status"
)
