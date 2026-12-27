#include "cwinmainqueue.h"

#ifdef _WIN32
#include <windows.h>

// libdispatch's hooks for a foreign run loop, the ones CFRunLoop uses. The
// handle is an auto-reset event, and the callback guards against re-entry.
extern void *_dispatch_get_main_queue_port_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *msg);

static HWND window;
static HANDLE served;

static LRESULT CALLBACK on_message(HWND w, UINT message, WPARAM wp, LPARAM lp) {
    if (message != WM_APP) return DefWindowProcW(w, message, wp, lp);
    _dispatch_main_queue_callback_4CF(NULL);
    SetEvent(served);
    return 0;
}

// Waits for each wake to be served before the next: posted messages go ahead of
// input and painting, so a backlog of them would freeze the window.
static DWORD WINAPI forward_wakes(void *queued) {
    while (WaitForSingleObject(queued, INFINITE) == WAIT_OBJECT_0) {
        if (!PostMessageW(window, WM_APP, 0, 0)) break;
        WaitForSingleObject(served, INFINITE);
    }
    return 0;
}

int32_t cwinmainqueue_serve(void) {
    if (window) return 1;
    WNDCLASSW type = {0};
    type.lpfnWndProc = on_message;
    type.hInstance = GetModuleHandleW(NULL);
    type.lpszClassName = L"TailscreenMainQueue";
    if (!RegisterClassW(&type)) return 0;
    served = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!served) return 0;
    // A window, not a thread message: modal loops (dragging, the capture
    // picker) deliver only the former.
    window = CreateWindowExW(0, type.lpszClassName, NULL, 0, 0, 0, 0, 0, HWND_MESSAGE, NULL,
                             type.hInstance, NULL);
    if (!window) return 0;
    HANDLE thread =
        CreateThread(NULL, 0, forward_wakes, _dispatch_get_main_queue_port_4CF(), 0, NULL);
    if (!thread) return 0;
    CloseHandle(thread);
    return 1;
}

#else
int32_t cwinmainqueue_serve(void) { return 0; }
#endif
