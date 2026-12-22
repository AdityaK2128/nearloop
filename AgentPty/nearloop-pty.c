// nearloop-pty: runs a coding agent in a terminal of its own and passes everything between it and the real terminal
// unchanged, so the agent looks and behaves as if started directly. It also lets Nearloop type into the agent, which
// is how dictation reaches an agent whose window isn't in front: Nearloop connects to a socket that only this user can
// open and writes what was said, as if typed.
//
//   nearloop-pty [--label TEXT] -- COMMAND [ARGUMENT...]
//
// While it runs, it keeps two files in the user's private temporary folder ($TMPDIR/nearloop-agents): <pid>.sock, the
// socket; <pid>.json, which names the session ({"pid", "label", "cwd"}) and whose modification time is the last time
// the person was in it (typing, or clicking into its window, which the terminal reports to agents that ask), so
// Nearloop can pick the session they were working in; and <pid>.typed, whose modification time is the last time they
// typed in it, so Nearloop knows whether a new dictation continues its last one. All go when it ends. The exit status
// is the command's (128 + the signal, if a signal ended it).

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <util.h>

#define MAX_CLIENTS 8

static struct termios original;
static int restore_terminal = 0;
static char socket_path[PATH_MAX];
static char info_path[PATH_MAX];
static char typed_path[PATH_MAX];
static volatile sig_atomic_t resized = 0;
static volatile sig_atomic_t hung_up = 0;

static void on_winch(int signal_number) { (void)signal_number; resized = 1; }
static void on_hangup(int signal_number) { (void)signal_number; hung_up = 1; }

static void clean_up(void) {
    if (restore_terminal) tcsetattr(STDIN_FILENO, TCSAFLUSH, &original);
    restore_terminal = 0;
    if (socket_path[0]) unlink(socket_path);
    if (info_path[0]) unlink(info_path);
    if (typed_path[0]) unlink(typed_path);
    socket_path[0] = info_path[0] = typed_path[0] = 0;
}

/// Writes all of `length` bytes, through interruptions; returns 0 when the other end is gone or the window closed.
static int write_all(int fd, const char *bytes, size_t length) {
    while (length > 0) {
        ssize_t written = write(fd, bytes, length);
        if (written < 0) {
            if (hung_up) return 0;
            if (errno == EINTR || errno == EAGAIN) continue;
            return 0;
        }
        bytes += written;
        length -= (size_t)written;
    }
    return 1;
}

/// Input on its way to the command: what was typed, pasted or dictated and it hasn't taken yet. It takes input only
/// as fast as it reads, so waiting for it here would stop its output, and one waiting to write would never read.
static char pending[1 << 16];
static size_t pending_length = 0;

static int room_for_input(size_t length) { return pending_length + length <= sizeof pending; }

/// Hands the command as much of the queue as it takes now.
static void send_pending(int master) {
    size_t sent = 0;
    while (sent < pending_length) {
        ssize_t written = write(master, pending + sent, pending_length - sent);
        if (written < 0 && errno == EINTR) continue;
        if (written < 0 && errno != EAGAIN) sent = pending_length;  // The command is gone: so is its input.
        if (written <= 0) break;
        sent += (size_t)written;
    }
    pending_length -= sent;
    memmove(pending, pending + sent, pending_length);
}

/// Queues input there is room for (`room_for_input`), and sends what goes at once.
static void send_input(int master, const char *bytes, size_t length) {
    memcpy(pending + pending_length, bytes, length);
    pending_length += length;
    send_pending(master);
}

/// The label as a JSON string's contents: quotes, backslashes and control characters escaped.
static void json_escape(const char *text, char *out, size_t size) {
    size_t used = 0;
    for (const unsigned char *c = (const unsigned char *)text; *c && used + 7 < size; c++) {
        if (*c == '"' || *c == '\\') { out[used++] = '\\'; out[used++] = (char)*c; }
        else if (*c < 0x20) used += (size_t)snprintf(out + used, size - used, "\\u%04x", *c);
        else out[used++] = (char)*c;
    }
    out[used] = 0;
}

/// $TMPDIR/nearloop-agents, private to this user; 0 when it can't be made.
static int session_folder(char *folder, size_t size) {
    char temporary[PATH_MAX];
    size_t length = confstr(_CS_DARWIN_USER_TEMP_DIR, temporary, sizeof temporary);
    if (length == 0 || length > sizeof temporary) {
        const char *environment = getenv("TMPDIR");
        if (!environment) return 0;
        snprintf(temporary, sizeof temporary, "%s/", environment);
    }
    snprintf(folder, size, "%snearloop-agents", temporary);
    if (mkdir(folder, 0700) != 0 && errno != EEXIST) return 0;
    struct stat info;
    if (lstat(folder, &info) != 0 || !S_ISDIR(info.st_mode) || info.st_uid != getuid()) return 0;
    chmod(folder, 0700);
    return 1;
}

/// The socket Nearloop types through; -1 when it can't be made (the agent still runs, only dictation can't reach it).
static int open_socket(const char *folder, const char *label) {
    snprintf(socket_path, sizeof socket_path, "%s/%d.sock", folder, (int)getpid());
    struct sockaddr_un address;
    memset(&address, 0, sizeof address);
    address.sun_family = AF_UNIX;
    if (strlen(socket_path) >= sizeof address.sun_path) { socket_path[0] = 0; return -1; }
    strcpy(address.sun_path, socket_path);
    unlink(socket_path);
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0) { socket_path[0] = 0; return -1; }
    mode_t before = umask(0077);
    int bound = bind(listener, (struct sockaddr *)&address, sizeof address);
    umask(before);
    if (bound != 0 || listen(listener, 4) != 0) { close(listener); socket_path[0] = 0; return -1; }
    fcntl(listener, F_SETFD, FD_CLOEXEC);

    char escaped_label[1024], escaped_folder[2 * PATH_MAX], cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof cwd)) cwd[0] = 0;
    json_escape(label, escaped_label, sizeof escaped_label);
    json_escape(cwd, escaped_folder, sizeof escaped_folder);
    snprintf(info_path, sizeof info_path, "%s/%d.json", folder, (int)getpid());
    FILE *file = fopen(info_path, "w");
    if (file) {
        fprintf(file, "{\"pid\": %d, \"label\": \"%s\", \"cwd\": \"%s\"}\n", (int)getpid(), escaped_label, escaped_folder);
        fclose(file);
        chmod(info_path, 0600);
    } else {
        info_path[0] = 0;
    }
    snprintf(typed_path, sizeof typed_path, "%s/%d.typed", folder, (int)getpid());
    int typed = open(typed_path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (typed >= 0) close(typed); else typed_path[0] = 0;
    return listener;
}

#define PRESSED_KEY 1
#define CAME_IN 2

/// What input says about the person: PRESSED_KEY when it holds anything but the terminal's focus reports, CAME_IN
/// when it holds the report of their coming into the window (ESC [ I). Their leaving it (ESC [ O) says neither: it
/// arrives as they go to another window, perhaps another agent's, and must not make this one the latest.
static int presence(const char *bytes, size_t length) {
    int seen = 0;
    for (size_t i = 0; i < length; i++) {
        if (bytes[i] == 0x1b && i + 2 < length && bytes[i + 1] == '[' && (bytes[i + 2] == 'I' || bytes[i + 2] == 'O')) {
            if (bytes[i + 2] == 'I') seen |= CAME_IN;
            i += 2;
            continue;
        }
        seen |= PRESSED_KEY;
    }
    return seen;
}

/// Milliseconds on the wall clock, for spacing out the file-time updates of a burst of keys.
static long long now_ms(void) {
    struct timeval now;
    gettimeofday(&now, NULL);
    return (long long)now.tv_sec * 1000 + now.tv_usec / 1000;
}

int main(int argc, char **argv) {
    const char *label = "";
    int first = 1;
    while (first < argc && strcmp(argv[first], "--") != 0) {
        if (strcmp(argv[first], "--label") == 0 && first + 1 < argc) { label = argv[first + 1]; first += 2; }
        else { fprintf(stderr, "nearloop-pty: unknown option %s\n", argv[first]); return 2; }
    }
    if (first >= argc - 1) {
        fprintf(stderr, "usage: nearloop-pty [--label TEXT] -- COMMAND [ARGUMENT...]\n");
        return 2;
    }
    char **command = argv + first + 1;

    int interactive = isatty(STDIN_FILENO);
    struct winsize size;
    memset(&size, 0, sizeof size);
    if (interactive) {
        tcgetattr(STDIN_FILENO, &original);
        ioctl(STDIN_FILENO, TIOCGWINSZ, &size);
    }
    int master = -1;
    pid_t child = forkpty(&master, NULL, interactive ? &original : NULL, interactive ? &size : NULL);
    if (child < 0) { perror("nearloop-pty"); return 1; }
    if (child == 0) {
        execvp(command[0], command);
        fprintf(stderr, "nearloop-pty: can't run %s: %s\n", command[0], strerror(errno));
        _exit(127);
    }

    fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK);

    atexit(clean_up);
    if (interactive) {
        struct termios raw = original;
        cfmakeraw(&raw);
        if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0) restore_terminal = 1;
    }
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_handler = on_winch;
    sigaction(SIGWINCH, &action, NULL);
    action.sa_handler = on_hangup;
    sigaction(SIGHUP, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    signal(SIGPIPE, SIG_IGN);

    char folder[PATH_MAX];
    int listener = session_folder(folder, sizeof folder) ? open_socket(folder, label) : -1;
    int clients[MAX_CLIENTS];
    for (int i = 0; i < MAX_CLIENTS; i++) clients[i] = -1;
    int input_open = 1;
    long long last_touch = 0, last_key = 0;
    char buffer[8192];
    int status = 0;
    int child_done = 0;

    while (!hung_up) {
        if (resized && interactive) {
            resized = 0;
            if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0) ioctl(master, TIOCSWINSZ, &size);
        }
        fd_set readable, writable;
        FD_ZERO(&readable);
        FD_ZERO(&writable);
        int highest = master;
        FD_SET(master, &readable);
        if (pending_length > 0) FD_SET(master, &writable);
        // With the queue full, more input waits where it is until the command has read some.
        int takes_input = room_for_input(sizeof buffer);
        if (input_open && takes_input) { FD_SET(STDIN_FILENO, &readable); if (STDIN_FILENO > highest) highest = STDIN_FILENO; }
        if (listener >= 0) { FD_SET(listener, &readable); if (listener > highest) highest = listener; }
        for (int i = 0; i < MAX_CLIENTS; i++) {
            if (clients[i] >= 0 && takes_input) { FD_SET(clients[i], &readable); if (clients[i] > highest) highest = clients[i]; }
        }
        struct timeval wait = {1, 0};
        int ready = select(highest + 1, &readable, &writable, NULL, &wait);
        if (ready < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (ready == 0) {
            // A command that ended while something it started still holds the terminal open.
            if (waitpid(child, &status, WNOHANG) == child) { child_done = 1; break; }
            continue;
        }
        if (FD_ISSET(master, &readable)) {
            ssize_t count = read(master, buffer, sizeof buffer);
            if (count <= 0) {
                if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
                break;  // The command closed its terminal: it has ended.
            }
            if (!write_all(STDOUT_FILENO, buffer, (size_t)count)) break;
        }
        if (FD_ISSET(master, &writable)) send_pending(master);
        if (input_open && FD_ISSET(STDIN_FILENO, &readable)) {
            ssize_t count = read(STDIN_FILENO, buffer, sizeof buffer);
            if (count <= 0) {
                if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
                input_open = 0;
            } else {
                send_input(master, buffer, (size_t)count);
                // Coming into the window always counts at once, so the window clicked into last is the latest even
                // within the same moment; keys count at most every 100 ms.
                long long now = now_ms();
                int seen = presence(buffer, (size_t)count);
                if (info_path[0] && ((seen & CAME_IN) || ((seen & PRESSED_KEY) && now - last_touch >= 100))) {
                    utimes(info_path, NULL);
                    last_touch = now;
                }
                if (typed_path[0] && (seen & PRESSED_KEY) && now - last_key >= 100) { utimes(typed_path, NULL); last_key = now; }
            }
        }
        if (listener >= 0 && FD_ISSET(listener, &readable)) {
            int client = accept(listener, NULL, NULL);
            if (client >= 0) {
                fcntl(client, F_SETFD, FD_CLOEXEC);
                int placed = 0;
                for (int i = 0; i < MAX_CLIENTS && !placed; i++) if (clients[i] < 0) { clients[i] = client; placed = 1; }
                if (!placed) close(client);
            }
        }
        for (int i = 0; i < MAX_CLIENTS; i++) {
            if (clients[i] < 0 || !FD_ISSET(clients[i], &readable) || !room_for_input(sizeof buffer)) continue;
            ssize_t count = read(clients[i], buffer, sizeof buffer);
            if (count <= 0) {
                if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
                close(clients[i]);
                clients[i] = -1;
            } else {
                send_input(master, buffer, (size_t)count);
            }
        }
    }

    if (hung_up && !child_done) kill(child, SIGHUP);
    clean_up();
    // Closed as a terminal's window is, so a command still writing to it gets an error instead of waiting for good.
    close(master);
    if (!child_done) {
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 1;
}
