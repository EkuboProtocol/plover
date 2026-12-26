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

// Read one canonical decimal field within Monero's block-number range.
static int read_field(const char **cursor, const char *label, unsigned *number) {
    size_t length = strlen(label);
    if (strncmp(*cursor, label, length)) return 0;
    const char *digits = *cursor + length;
    size_t count = strspn(digits, "0123456789");
    if (!count || count > 9 || (count > 1 && *digits == '0')) return 0;
    unsigned value = 0;
    for (size_t i = 0; i < count; ++i) value = value * 10 + (unsigned)(digits[i] - '0');
    if (value > 500000000) return 0;
    *number = value;
    *cursor = digits + count;
    return 1;
}

// Zero marks a pull starting. Only return the positive node height on receipt.
// Never forward the wallet's start height, free-form text or transaction data.
static void report_batch(const char *line) {
    const char *cursor = strstr(line, "Pulling blocks: start_height ");
    unsigned start, count, height, pool, head = 0;
    if (cursor) {
        if (!read_field(&cursor, "Pulling blocks: start_height ", &start)) return;
    } else {
        cursor = strstr(line, "Pulled blocks: blocks_start_height ");
        if (!cursor || !read_field(&cursor, "Pulled blocks: blocks_start_height ", &start) ||
            !read_field(&cursor, ", count ", &count) || count > 1000 ||
            !read_field(&cursor, ", height ", &height) || height != start + count ||
            !read_field(&cursor, ", node height ", &head) || !head ||
            !read_field(&cursor, ", pool info ", &pool) || pool > 2) return;
    }
    if (*cursor && strcmp(cursor, "\r") && strcmp(cursor, "\033[0m")) return;
    char report[12];
    int length = snprintf(report, sizeof report, "%u\n", head);
    // A slow UI must never stall the wallet or delay shutdown.
    if (length > 0 && (size_t)length < sizeof report) (void)write(STDOUT_FILENO, report, (size_t)length);
}

static int drain(int fd) {
    static char line[512];
    static size_t used;
    char buffer[8192];
    ssize_t count = read(fd, buffer, sizeof buffer);
    if (count <= 0) return count == 0 || errno != EINTR ? -1 : 0;
    for (ssize_t i = 0; i < count; ++i) {
        if (buffer[i] == '\n') {
            if (used < sizeof line && !memchr(line, 0, used)) {
                line[used] = 0;
                report_batch(line);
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
