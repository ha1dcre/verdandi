/*
 * crone's liblo callbacks, without JACK: the error handler with null strings (verdandi#3), and
 * dropRemote, which lets only messages from this machine through (sent once to 127.0.0.1 and,
 * when the Mac has a network address, once to that address).
 * From the repo root:
 * c++ -std=c++14 -fno-access-control -Icrone -Icrone/src -Icrone/softcut/softcut-lib/include \
 *     -Ithird-party/concurrentqueue -Ithird-party/readerwriterqueue -I"$(brew --prefix)/include" \
 *     macos/tests/osc_error_test.cc -L"$(brew --prefix)/lib" -llo -o /tmp/osc_error_test && /tmp/osc_error_test
 */
#include "OscInterface.h"
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <sstream>
#include <string>
#include <unistd.h>

static int hits;

static int count(const char *, const char *, lo_arg **, int, lo_message, void *) {
    hits++;
    return 0;
}

// first IPv4 address of this machine that is not loopback, or "" without a network
static std::string networkAddress() {
    std::string found;
    ifaddrs *list = nullptr;
    if (getifaddrs(&list) != 0) return found;
    for (ifaddrs *i = list; i != nullptr && found.empty(); i = i->ifa_next) {
        if (i->ifa_addr == nullptr || i->ifa_addr->sa_family != AF_INET) continue;
        char buf[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &reinterpret_cast<sockaddr_in *>(i->ifa_addr)->sin_addr, buf, sizeof buf);
        if (std::string(buf).rfind("127.", 0) != 0) found = buf;
    }
    freeifaddrs(list);
    return found;
}

static int sendPing(const char *host) {
    int before = hits;
    lo_address a = lo_address_new(host, "19996");
    lo_send(a, "/ping", "");
    lo_address_free(a);
    usleep(200000);
    return hits - before;
}

static int testDropRemote() {
    lo_server_thread st = lo_server_thread_new("19996", nullptr);
    if (st == nullptr) {
        std::cerr << "cannot open test port 19996\n";
        return 1;
    }
    lo_server_thread_add_method(st, nullptr, nullptr, crone::OscInterface::dropRemote, nullptr);
    lo_server_thread_add_method(st, "/ping", "", count, nullptr);
    lo_server_thread_start(st);
    int failed = 0;
    if (sendPing("127.0.0.1") != 1) {
        std::cerr << "message from 127.0.0.1 was dropped\n";
        failed = 1;
    }
    std::string lan = networkAddress();
    if (lan.empty()) {
        std::cerr << "no network address, remote case skipped\n";
    } else if (sendPing(lan.c_str()) != 0) {
        std::cerr << "message to " << lan << " got through\n";
        failed = 1;
    }
    lo_server_thread_free(st);
    return failed;
}

int main() {
    std::ostringstream log;
    auto *previous = std::cerr.rdbuf(log.rdbuf());
    crone::OscInterface::handleLoError(1, "invalid message", nullptr);
    crone::OscInterface::handleLoError(2, nullptr, "/hello");
    crone::OscInterface::handleLoError(3, nullptr, nullptr);
    crone::OscInterface::handleLoError(4, "bad type", "/hello");
    std::cerr.rdbuf(previous);

    if (log.str() != "liblo error: 1; invalid message; (null)\n"
                     "liblo error: 2; (null); /hello\n"
                     "liblo error: 3; (null); (null)\n"
                     "liblo error: 4; bad type; /hello\n") {
        std::cerr << "Unexpected liblo error output:\n" << log.str();
        return 1;
    }
    return testDropRemote();
}
