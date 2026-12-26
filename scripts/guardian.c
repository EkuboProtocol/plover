// The UI owns the input pipe. Losing it (including
// SIGKILL of the UI) must never leave an unlocked wallet daemon behind.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

// Wallet RPC exposes the local scan height but not the daemon height. Extract
// the latter from wallet2's existing block-batch status, without another
// network request. Do not relay any free-form text, paths or transaction data.
// This value only informs the display, never wallet or spend decisions.
static void report_head(const char *line) {
    const char *batch = strstr(line, "Pulled blocks: blocks_start_height ");
    if (!batch) return;
    const char *digits = strstr(batch, ", node height ");
    if (!digits) return;
    digits += strlen(", node height ");
    size_t length = strspn(digits, "0123456789");
    if (!length || length > 10 || *digits == '0' || strncmp(digits + length, ", pool info ", 12)) return;
    char report[12];
    memcpy(report, digits, length);
    report[length] = '\n';
    // A slow UI must never stall the wallet or delay shutdown.
    (void)write(STDOUT_FILENO, report, length + 1);
}

static int drain(int fd) {
    static char line[512];
    static size_t used;
    char buffer[8192];
    ssize_t count = read(fd, buffer, sizeof buffer);
    if (count <= 0) return count == 0 || errno != EINTR ? -1 : 0;
    for (ssize_t i = 0; i < count; ++i) {
        if (buffer[i] == '\n') {
            if (used < sizeof line) {
                line[used] = 0;
                report_head(line);
            }
            memset_s(line, sizeof line, 0, sizeof line);
            used = 0;
        } else if (used < sizeof line) {
            line[used++] = buffer[i];
        }
    }
    memset_s(buffer, sizeof buffer, 0, sizeof buffer);
    return 0;
}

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
    int notices[2];
    if (pipe(notices)) return 1;
    pid_t child = fork();
    if (child < 0) return 1;
    if (!child) {
        if (dup2(input[0], STDIN_FILENO) < 0) _exit(1);
        close(input[0]);
        close(notices[0]);
        if (dup2(notices[1], STDOUT_FILENO) < 0) _exit(1);
        close(notices[1]);
        argv[0] = "/usr/bin/sandbox-exec";
        execv(argv[0], argv);
        _exit(1);
    }
    close(input[0]);
    close(notices[1]);
    signal(SIGPIPE, SIG_IGN);
    if (fcntl(STDOUT_FILENO, F_SETFL, O_NONBLOCK) == -1) close(STDOUT_FILENO);
    int status;
    struct pollfd watch[] = {{STDIN_FILENO, POLLIN, 0}, {notices[0], POLLIN, 0}};
    for (;;) {
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child) return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
        if (result < 0 && errno != EINTR) return 1;
        int event = poll(watch, 2, 200);
        if (event < 0 && errno == EINTR) continue;
        if (event < 0 || watch[0].revents) break;
        if (watch[1].revents && drain(notices[0]) < 0) watch[1].fd = -1;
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
