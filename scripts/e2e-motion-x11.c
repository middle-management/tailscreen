// A window that changes colour 30 times a second, for `e2e-calls.sh`: a still
// screen gives the encoder nothing to send. cc e2e-motion-x11.c -lX11
#include <X11/Xlib.h>
#include <unistd.h>

int main(void) {
    Display *display = XOpenDisplay(NULL);
    if (!display) return 1;
    XSetWindowAttributes attributes = {.override_redirect = True};
    Window window = XCreateWindow(
        display, DefaultRootWindow(display), 0, 0, 320, 240, 0, CopyFromParent, InputOutput,
        CopyFromParent, CWOverrideRedirect, &attributes);
    XMapRaised(display, window);
    for (unsigned long step = 0;; step++) {
        XSetWindowBackground(display, window, (step * 0x050301) & 0xffffff);
        XClearWindow(display, window);
        XRaiseWindow(display, window);
        XSync(display, False);
        usleep(1000000 / 30);
    }
}
