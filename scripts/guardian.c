// The only inherited connection to the UI is a pipe. Losing it (including
// SIGKILL of the UI) must never leave an unlocked wallet daemon behind.
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    struct rlimit limit = {0, 0};
    if (argc < 5 || setrlimit(RLIMIT_CORE, &limit)) return 1;
    char config[128] = {0};
    if (!fgets(config, sizeof config, stdin) || !strchr(config, '\n')) return 1;
    int input[2];
    if (pipe(input)) return 1;
    size_t length = strlen(config);
    if (write(input[1], config, length) != (ssize_t)length) return 1;
    memset_s(config, sizeof config, 0, sizeof config);
    close(input[1]);
    pid_t child = fork();
    if (child < 0) return 1;
    if (!child) {
        if (dup2(input[0], STDIN_FILENO) < 0) _exit(1);
        close(input[0]);
        argv[0] = "/usr/bin/sandbox-exec";
        execv(argv[0], argv);
        _exit(1);
    }
    close(input[0]);
    int status;
    struct pollfd watch = {STDIN_FILENO, POLLIN, 0};
    for (;;) {
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child) return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
        if (result < 0 && errno != EINTR) return 1;
        int event = poll(&watch, 1, 200);
        if (event > 0 || (event < 0 && errno != EINTR)) break;
    }
    kill(child, SIGTERM);
    for (int i = 0; i < 60; ++i) {
        if (waitpid(child, &status, WNOHANG) == child) return 0;
        usleep(50000);
    }
    kill(child, SIGKILL);
    waitpid(child, &status, 0);
    return 1;
}
