#ifndef CWINMAINQUEUE_H
#define CWINMAINQUEUE_H
#include <stdint.h>

// Run main-queue (and so main-actor) work as soon as it is queued. swift-winui
// looks for it every 50 ms at best, and up to a second apart while the window
// is idle. Call once, on the UI thread, after the app has started: creating a
// window earlier would fix the process's DPI awareness before swift-winui sets
// it, which it treats as fatal. Returns 1 on success.
int32_t cwinmainqueue_serve(void);

#endif
