#import <Foundation/Foundation.h>
#import "ios_system.h"

// The two sed scripts from the Autoconf LINENO fallback.
#define NUMBER_LINES "sed -n 'p\n/[$]LINENO/=\n'"
#define REPLACE_LINENO "sed 't clear\n:clear\ns/[$]LINENO.*/&-/\nt lineno\nb\n" \
    ":lineno\nN\n:loop\ns/[$]LINENO\\([^a-zA-Z0-9_].*\\n\\)\\(.*\\)/\\2\\1\\2/\n" \
    "t loop\ns/-\\n.*//\n'"

static BOOL checkOutput(const char *mode, int status, NSData *expected) {
    NSData *actual = [NSData dataWithContentsOfFile:@"actual"];
    if (status != 0 || ![actual isEqualToData:expected]) {
        fprintf(stderr, "%s: status=%d, output=%zu bytes, expected=%zu bytes\n",
                mode, status, (size_t)actual.length, (size_t)expected.length);
        return NO;
    }
    return YES;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(10);
        initializeEnvironment();
        ios_switchSession("sed-reentry");
        ios_setStreams(stdin, stdout, stderr);
        replaceCommand(@"sed", @"sed_main", false);

        int status = ios_system("sed -e ':again' -e 'b again' /dev/null");
        if (status != 0) {
            fprintf(stderr, "first sed status=%d\n", status);
            return 1;
        }

        status = ios_system("sed -e 's/a/b/' /dev/null");
        if (status != 0) {
            fprintf(stderr, "second sed status=%d\n", status);
            return 1;
        }

        puts("PASS: consecutive sed invocations");
        fflush(stdout);

        NSData *expected = [NSData dataWithContentsOfFile:@"expected"];
        if (expected.length == 0) return 1;
        if (ios_system(NUMBER_LINES " < input > numbered") != 0 ||
            !checkOutput("sequential LINENO", ios_system(REPLACE_LINENO " < numbered > actual"), expected)) {
            return 1;
        }
        puts("PASS: sequential Autoconf LINENO stages");
        fflush(stdout);
        if (argc == 2 && strcmp(argv[1], "sequential") == 0) return 0;

        if (unlink("actual") != 0 ||
            !checkOutput("early quit", ios_system("sed 1q < sample > actual"), [@"first\n" dataUsingEncoding:NSUTF8StringEncoding])) {
            return 1;
        }
        if (unlink("actual") != 0 ||
            !checkOutput("after quit", ios_system("sed -n 2p < sample > actual"), [@"second\n" dataUsingEncoding:NSUTF8StringEncoding])) {
            return 1;
        }
        status = ios_system("sed -i .bak s/a/b/ < sample > inplace.out 2> inplace.err");
        NSString *error = [NSString stringWithContentsOfFile:@"inplace.err" encoding:NSUTF8StringEncoding error:NULL];
        NSData *output = [NSData dataWithContentsOfFile:@"inplace.out"];
        if (status != 1 || ![error containsString:@"-i may not be used with stdin"] || !output || output.length != 0) {
            fprintf(stderr, "in-place stdin: status=%d, error=%s\n", status, error.UTF8String);
            return 1;
        }
        puts("PASS: early quit and rejected in-place stdin");
        fflush(stdout);

        for (int i = 0; i < 20; i++) {
            if (unlink("actual") != 0) return 1;
            status = ios_system(NUMBER_LINES " < input | " REPLACE_LINENO " > actual");
            if (!checkOutput("piped LINENO", status, expected)) return 1;
        }
        puts("PASS: 20 concurrent Autoconf LINENO pipelines");
        return 0;
    }
}
