#include "cgtkvideo.h"
#include <stddef.h>
#include <sys/eventfd.h>

// Declared here, as in cgtkvideo.c, so this target needs no glib headers.
extern unsigned int g_unix_fd_add(int fd, int condition, int (*function)(int, int, void *), void *data);
#define G_IO_IN 1

// libdispatch's hooks for a foreign run loop; Foundation's own loop is built on
// the same two. The callback guards against re-entry itself.
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *msg);

static int run_main_queue(int fd, int condition, void *data) {
    (void)condition;
    (void)data;
    // Taken before draining, so work queued meanwhile wakes us again.
    eventfd_t wakes;
    (void)eventfd_read(fd, &wakes);
    _dispatch_main_queue_callback_4CF(NULL);
    return 1;
}

void cgtkvideo_serve_main_queue(void) {
    g_unix_fd_add(_dispatch_get_main_queue_handle_4CF(), G_IO_IN, run_main_queue, NULL);
}
