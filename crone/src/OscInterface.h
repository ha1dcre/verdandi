#include <utility>

//
// Created by ezra on 11/4/18.
//

#ifndef CRONE_OSCINTERFACE_H
#define CRONE_OSCINTERFACE_H

#include <cstring>
#include <iostream>
#include <string>
#include <vector>

#include <array>
#include <lo/lo.h>

#include "MixerClient.h"
#include "SoftcutClient.h"

// FIXME: didn't realize that liblo has a perfectly ok-looking cpp interface already. this could be cleaner.
// having a custom method wrapper is probably fine, easier to refactor if we move to different IPC.

namespace crone {
using std::string;

class OscInterface {

  private:
    static lo_server_thread st;

    static bool quitFlag;
    static string port;
    static unsigned int numMethods;
    enum { MaxNumMethods = 256 };

    // OscMethod: thin wrapper for passing lambdas to OSC server thread
    class OscMethod {
        typedef void (*Handler)(lo_arg **argv, int argc);

      public:
        string path;
        string format;
        OscMethod() = default;
        OscMethod(string p, string f, Handler h);
        Handler handler;
    };

    static std::array<OscMethod, MaxNumMethods> methods;
    static MixerClient *mixerClient;
    static SoftcutClient *softCutClient;

  private:
    typedef void (*Handler)(lo_arg **argv, int argc);
    static void handleLoError(int num, const char *m, const char *path) {
        // liblo passes a null msg or path for some malformed packets
        std::cerr << "liblo error: " << num << "; " << (m ? m : "(null)") << "; "
                  << (path ? path : "(null)") << std::endl;
    }

    // only matron and sclang on this machine talk to crone. liblo binds the port on every
    // interface, so drop whatever arrives from elsewhere (0: handled, no other method sees it)
    static int dropRemote(const char *, const char *, lo_arg **, int, lo_message msg, void *) {
        const char *host = lo_address_get_hostname(lo_message_get_source(msg));
        bool local = host != nullptr && (std::strcmp(host, "127.0.0.1") == 0 || std::strcmp(host, "::1") == 0);
        return local ? 1 : 0;
    }

    static void addServerMethod(const char *path, const char *format, Handler handler);

    static void addServerMethods();

  public:
    static void init(MixerClient *m, SoftcutClient *sc);
    static void deinit();
    static void printServerMethods();

    static bool shouldQuit() {
        return quitFlag;
    }
    static std::string getPortNumber() {
        return port;
    }
};
} // namespace crone

#endif // CRONE_OSCINTERFACE_H
