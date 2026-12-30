#!/usr/bin/env bash
# Exercise the real request loop and both clients without initializing CUDA.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
pid=
cleanup() {
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
export GPUCC_DAEMON_SOCK="$tmp/compiler"
unset GPUCC_DAEMON_DEBUG
cat >"$tmp/check.cpp" <<'CPP'
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>
#include <cerrno>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/syscall.h>

struct DaemonState { void init_once() {} };
struct CliOpts { bool show_help = false; };
static bool parse_cli_opts(int, char**, CliOpts&) { return true; }
static void print_usage(FILE*) { std::abort(); }
CPP
sed -n '/^static constexpr uint32_t DAEMON_MAGIC/,/^static int run_compile_and_link(.* {$/ { /^static int run_compile_and_link(.* {$/!p; }' src/main.cu >>"$tmp/check.cpp"
cat >>"$tmp/check.cpp" <<'CPP'
static int run_compile_and_link(const CliOpts&, DaemonState*) {
    FILE* f = fopen("calls", "a");
    if (!f) return 1;
    fputs("called\n", f);
    return fclose(f);
}
int main(int argc, char** argv) {
    auto sock = default_daemon_sock();
    std::string mode = argv[1];
    if (mode == "server") return run_daemon_server(sock);
    if (mode == "missing") {
        int fd = connect_daemon_sock(sock);
        if (fd < 0) return 1;
        std::vector<uint8_t> req;
        write_u32(req, DAEMON_MAGIC);
        write_u32(req, DCMD_COMPILE);
        write_str(req, argv[2]);
        write_u32(req, 0);
        write_u32(req, 1);
        write_str(req, "gpucc");
        uint32_t rc;
        std::string out, err;
        return !(write_all_fd(fd, req.data(), req.size()) && read_u32_fd(fd, rc) &&
                 read_str_fd(fd, out) && read_str_fd(fd, err) && rc == 1 &&
                 out.empty() && err.find("cannot enter client working directory") != std::string::npos);
    }
    return run_daemon_client(argc, argv, sock, mode=="stop", "");
}
CPP
"${CXX:-c++}" -std=c++17 -Wall -Wextra "$tmp/check.cpp" -o "$tmp/check"
"${CC:-cc}" -Wall -Wextra src/gpucc_client.c -o "$tmp/client"
"$tmp/check" server &
pid=$!
for i in {1..100}; do [[ ! -S $GPUCC_DAEMON_SOCK ]] || break; sleep 0.02; done
test -S "$GPUCC_DAEMON_SOCK"
mkdir "$tmp/first" "$tmp/last"
(cd "$tmp/first" && "$tmp/check" compile)
"$tmp/check" missing "$tmp/gone"
"$tmp/check" missing .
for client in check client; do
    mkdir "$tmp/deleted"
    (
        cd "$tmp/deleted"
        rmdir "$tmp/deleted"
        if "$tmp/$client" compile 2>"$tmp/err"; then exit 1; fi
        grep -q 'cannot determine working directory' "$tmp/err"
    )
done
(cd "$tmp/last" && "$tmp/client" compile)
"$tmp/check" stop
wait "$pid"
pid=
for dir in first last; do
    printf 'called\n' | cmp - "$tmp/$dir/calls"
done
echo 'Daemon working directory checks passed'
