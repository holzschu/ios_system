#ifndef IOS_SPAWN_H
#define IOS_SPAWN_H
#include <sys/types.h>
#include <stddef.h>
#include <stdbool.h>
#include <sys/resource.h>
#include <stdio.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Isolated worker processes inherit only stdin, stdout and stderr.
 * Admission returns EAGAIN when all worker PID slots are in use. This does
 * not affect the separate legacy command PID allocator. */
typedef struct { int source, target; } ios_spawn_action;
typedef struct {
    ios_spawn_action *actions;
    size_t count;
    char *cwd;
} ios_posix_spawn_file_actions_t;
int ios_posix_spawn_file_actions_init(ios_posix_spawn_file_actions_t *);
int ios_posix_spawn_file_actions_destroy(ios_posix_spawn_file_actions_t *);
int ios_posix_spawn_file_actions_adddup2(ios_posix_spawn_file_actions_t *, int, int);
int ios_posix_spawn_file_actions_addclose(ios_posix_spawn_file_actions_t *, int);
int ios_posix_spawn_file_actions_addchdir_np(ios_posix_spawn_file_actions_t *, const char *);
int ios_posix_spawn(pid_t *, const char *, const ios_posix_spawn_file_actions_t *, const void *, char *const [], char *const []);
/* Like ios_posix_spawn, but route terminal Ctrl-C and Ctrl-D to this
 * interactive SFTP escape while it is active. */
int ios_spawn_sftp_escape(pid_t *, const char *, const ios_posix_spawn_file_actions_t *, const void *, char *const [], char *const []);
/* Stock transfer clients may lend their virtual terminal input to SSH without
 * replacing the child's protocol streams. A noninteractive caller lends nothing. */
int ios_posix_spawn_with_secret_input(pid_t *, const char *, const ios_posix_spawn_file_actions_t *, char *const [], char *const []);
/* Preflight an exact MAIN or SELF command registry key without loading an image.
 * Returns 0 if its entry point is present or an errno value otherwise.
 * Does not search PATH, expand aliases, allocate a PID, or start a command. */
int ios_check_registered_worker_image(const char *image);
/* Start an exact registered command in an isolated worker's idle session.
 * The worker sets its streams and environment before calling this function.
 * Call on the thread holding an ordinary ios_fork reservation, which this
 * consumes even on rejection. Returns an errno value. The caller owns the
 * streams until ios_waitpid(pid). argv does not select the image or go
 * through a shell and is copied before the call returns. */
int ios_start_registered_worker_root(const char *image, char *const argv[]);
/* True on the typed root command thread, not on its launcher or children. */
bool ios_is_registered_worker_root(void);
/* Stage one exact MAIN/SELF or bundled framework image on the registered root.
 * The engine must unwind and return immediately after success. The replacement
 * then runs on this thread under the existing PID. All inputs are copied or
 * duplicated. As with the original root, commands borrow thread_stdin,
 * thread_stdout and thread_stderr. They must not fclose them or close their
 * descriptors. Returns an errno value, leaving the command intact on refusal. */
int ios_stage_registered_worker_exec(const char *image, char *const argv[], char *const envp[],
                                     const int streams[3], int directory);
/* The same handoff for a command entered through ios_system. The calling
 * thread must own the current PID when staging and when committing the
 * directory and environment. Later pipeline starts can change ios_currentPid().
 * Use ios_commandPid() for command identity. This does not confer worker-root status. */
int ios_stage_command_exec(const char *image, char *const argv[], char *const envp[],
                           const int streams[3], int directory);
/* Start a registered image in another isolated worker, without shell or host
 * fallback. argv is data; image is an exact registry key. On success *pid is
 * the allocated worker PID and the caller must reap it. On error *pid is
 * unchanged. Supports the existing stdin/stdout/stderr file actions only. */
int ios_posix_spawn_registered(pid_t *pid, const char *image, const ios_posix_spawn_file_actions_t *actions,
                               char *const argv[], char *const envp[]);
/* The worker owns this stream; borrowers must not close it. */
void ios_setSecretInput(FILE *);
FILE *ios_getSecretInput(void);
/* Private operations implemented by the embedding worker broker. */
enum { IOS_WORKER_GETPID, IOS_WORKER_GETPPID, IOS_WORKER_GETPGID, IOS_WORKER_SETPGID,
       IOS_WORKER_GETSID, IOS_WORKER_SETSID, IOS_WORKER_SIGNAL };
/* Native terminal bridge. ENOTTY from the worker leaves the descriptor to Darwin. */
enum { IOS_WORKER_TTY_GETATTR, IOS_WORKER_TTY_SETATTR, IOS_WORKER_TTY_GETPGRP, IOS_WORKER_TTY_SETPGRP };
/* Probe an unreaped ios_posix_spawn PID with signal 0, or queue a broker
 * cancellation request with SIGHUP, SIGINT, SIGQUIT, SIGKILL or SIGTERM.
 * Returns an errno value (0 on success); never sends a host signal. An
 * observed completion is preserved. A concurrent exit can race cancellation
 * on brokers that do not distinguish the two. */
#define IOS_WORKER_KILL_SUPPORTED 1
int ios_kill_worker(pid_t, int);
/* Report readiness of an owned, unreaped worker without consuming its
 * status or PID. Returns PID, 0 while active, or -1 with errno. */
#define IOS_WORKER_PEEK_SUPPORTED 1
pid_t ios_peek_worker(pid_t pid);
/* Reap an ios_posix_spawn PID; options is 0 or WNOHANG. Returns PID, 0 while
 * running, or -1 with errno. Even after cancellation, the caller must reap the
 * child to release its PID. For status without usage, waitpid and
 * ios_full_waitpid also reap a positive worker PID. They accept WUNTRACED
 * and WCONTINUED, but workers report termination only. ios_waitpid only
 * blocks. Only one waiter may reap a child. Status uses waitpid
 * encoding (acknowledged ios_kill_worker cancellation: signal termination;
 * legacy ios_killpid cancellation: exit 128 + signal; worker transport
 * failure: exit 125).
 * Optional usage is the isolated worker's RUSAGE_SELF snapshot at command exit,
 * including process startup. availability is required when usage is requested;
 * zero means unavailable (including cancellation), never a measured zero. */
pid_t ios_wait4(pid_t, int *, int, struct rusage *, int *availability);
#ifdef __cplusplus
}
#endif
#endif
