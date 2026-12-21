/*
 * Exercise crone's private liblo callback without opening a socket or starting JACK.
 * From the repo root:
 * c++ -std=c++14 -fno-access-control -Icrone -Icrone/src -Icrone/softcut/softcut-lib/include \
 *     -Ithird-party/concurrentqueue -Ithird-party/readerwriterqueue -I"$(brew --prefix)/include" \
 *     macos/tests/osc_error_test.cc -o /tmp/osc_error_test && /tmp/osc_error_test
 */
#include "OscInterface.h"
#include <sstream>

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
}
