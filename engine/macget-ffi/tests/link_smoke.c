/* Links libmacget_ffi.a the way the app will (Apple clang + ld) and calls
 * the entry points that need no network. Built and run by engine.yml. */
#include <stdio.h>
#include <string.h>
#include "macget.h"

int main(void) {
    const char *v = mg_version();
    if (v == NULL || strlen(v) == 0) { fprintf(stderr, "no version\n"); return 1; }
    if (mg_start("{}", NULL, NULL) != 0) { fprintf(stderr, "invalid spec was accepted\n"); return 1; }
    if (mg_send(12345, "{\"type\":\"cancel\"}") != MG_UNKNOWN_HANDLE) { fprintf(stderr, "unknown handle accepted\n"); return 1; }
    if (mg_send(12345, "{nope") != MG_BAD_JSON) { fprintf(stderr, "bad JSON accepted\n"); return 1; }
    mg_set_rate_limit(0);
    if (mg_torrents_open("{}") != 0) { fprintf(stderr, "torrents did not open\n"); return 1; }
    if (mg_torrent_start("{}", NULL, NULL) != 0) { fprintf(stderr, "invalid torrent spec was accepted\n"); return 1; }
    mg_torrents_close();
    printf("macget-ffi %s links and answers\n", v);
    return 0;
}
