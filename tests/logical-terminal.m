#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>
#include "ios_system.h"

static struct stat terminal;
static struct termios current;
static int foreground = 731;
void ashell_worker_spawn(void) {}
int ashell_worker_native_terminal_control(int fd, int op, int value, struct termios *attrs) {
    struct stat info;
    if (fstat(fd, &info)) return -errno;
    if (info.st_ino != terminal.st_ino || info.st_dev != terminal.st_dev) return -ENOTTY;
    switch (op) {
        case 0: *attrs = current; return 0;
        case 1: if (value != TCSANOW) return -EINVAL; current = *attrs; return 0;
        case 2: return foreground;
        case 3: foreground = value; return 0;
        default: return -EINVAL;
    }
}

int main(void) {
    @autoreleasepool {
        void *image = dlopen("@rpath/ios_system.framework/ios_system", RTLD_NOW | RTLD_NOLOAD);
        if (!image) return 2;
        int (*is_terminal)(int) = dlsym(image, "isatty");
        int (*get_attrs)(int, struct termios *) = dlsym(image, "tcgetattr");
        int (*set_attrs)(int, int, const struct termios *) = dlsym(image, "tcsetattr");
        pid_t (*get_group)(int) = dlsym(image, "tcgetpgrp");
        int (*set_group)(int, pid_t) = dlsym(image, "tcsetpgrp");
        int (*tty_open)(const char *, int, ...) = dlsym(image, "open");
        int (*tty_ioctl)(int, unsigned long, ...) = dlsym(image, "ioctl");
        if (!is_terminal || !get_attrs || !set_attrs || !get_group || !set_group || !tty_open || !tty_ioctl) {
            puts("missing native terminal entry point");
            return 3;
        }
        int sockets[2], unrelated[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) || pipe(unrelated) || fstat(sockets[0], &terminal)) return 4;
        FILE *stream = fdopen(sockets[0], "r+");
        if (!stream) return 4;
        static const char session[] = "logical-terminal";
        ios_switchSession(session);
        ios_setContext(session);
        ios_settty(stream);
        ios_setWindowSize(91, 29, session);
        current.c_lflag = ISIG;
        struct termios attributes;
        if (!is_terminal(sockets[0]) || get_attrs(sockets[0], &attributes) || attributes.c_lflag != ISIG) {
            puts("logical socket did not expose terminal attributes");
            return 5;
        }
        attributes.c_lflag = ICANON;
        if (set_attrs(sockets[0], TCSANOW, &attributes) || get_attrs(sockets[0], &attributes) || attributes.c_lflag != ICANON) return 6;
        if (get_group(sockets[0]) != 731 || set_group(sockets[0], 732) || get_group(sockets[0]) != 732) return 7;
        int duplicate = tty_open("/dev/tty", O_RDWR | O_CLOEXEC);
        if (duplicate < 0 || duplicate == sockets[0] || !(fcntl(duplicate, F_GETFD) & FD_CLOEXEC) || !is_terminal(duplicate)) {
            puts("logical terminal rejected a duplex open");
            return 8;
        }
        if (tty_open("/dev/tty", O_RDWR | O_NONBLOCK) != -1 || errno != ENOTSUP) return 11;
        struct termios via_ioctl;
        if (tty_ioctl(duplicate, TIOCGETA, &via_ioctl) || via_ioctl.c_lflag != ICANON) {
            puts("logical terminal attributes unavailable through ioctl");
            return 12;
        }
        via_ioctl.c_lflag = ISIG;
        if (tty_ioctl(duplicate, TIOCSETA, &via_ioctl) || get_attrs(duplicate, &attributes) || attributes.c_lflag != ISIG) return 13;
        pid_t group = 733;
        if (tty_ioctl(duplicate, TIOCSPGRP, &group) || get_group(duplicate) != 733) return 14;
        group = 0;
        if (tty_ioctl(duplicate, TIOCGPGRP, &group) || group != 733) return 15;
        struct winsize size = {0};
        if (tty_ioctl(duplicate, TIOCGWINSZ, &size) || size.ws_col != 91 || size.ws_row != 29) return 9;
        close(duplicate);
        if (!is_terminal(sockets[0]) || is_terminal(unrelated[0]) || tty_ioctl(unrelated[0], TIOCGWINSZ, &size) != -1 || errno != ENOTTY) return 10;
        puts("PASS: logical socket terminal attributes, group, independent descriptor, geometry and unrelated-pipe fallback");
        return 0;
    }
}
