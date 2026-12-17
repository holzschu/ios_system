#import <Foundation/Foundation.h>
#import "ios_system.h"

int main(void) {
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
        return 0;
    }
}
