#include "keyhook.h"

#include <windows.h>

#include <atomic>
#include <thread>

namespace {

std::atomic<RingxKeyCallback> g_callback{nullptr};
HHOOK g_hook = nullptr;
std::thread g_thread;
std::atomic<DWORD> g_hook_thread_id{0};
// Signalled once the hook thread has created its message queue and
// attempted the hook install — the install outcome rides in g_hook
// (process-lifetime event, closed by the OS at exit).
HANDLE g_ready = nullptr;

// Injected events are skipped so Ringx never reacts to synthetic keystrokes
// (other tools, remote input, accessibility software).
bool IsInjected(const KBDLLHOOKSTRUCT& info) {
  return (info.flags & LLKHF_INJECTED) != 0;
}

LRESULT CALLBACK HookProc(int code, WPARAM wparam, LPARAM lparam) {
  if (code == HC_ACTION) {
    const auto* info = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lparam);
    if (info != nullptr && !IsInjected(*info)) {
      const bool is_down = (wparam == WM_KEYDOWN || wparam == WM_SYSKEYDOWN);
      RingxKeyCallback cb = g_callback.load(std::memory_order_relaxed);
      if (cb != nullptr) {
        cb(info->vkCode, is_down ? 1 : 0);
      }
    }
  }
  return CallNextHookEx(nullptr, code, wparam, lparam);
}

void HookThreadMain() {
  // Create this thread's message queue FIRST: PostThreadMessage(WM_QUIT)
  // silently fails against a queue-less thread (MSDN), so the queue must
  // exist before the id below is published.
  MSG msg;
  PeekMessageW(&msg, nullptr, 0, 0, PM_NOREMOVE);
  g_hook = SetWindowsHookExW(WH_KEYBOARD_LL, HookProc,
                             GetModuleHandleW(nullptr), 0);
  if (g_hook == nullptr) {
    // Publish nothing: start() must report failure, and there is no
    // pump to run without a hook.
    if (g_ready != nullptr) SetEvent(g_ready);
    return;
  }
  g_hook_thread_id.store(GetCurrentThreadId(), std::memory_order_release);
  if (g_ready != nullptr) SetEvent(g_ready);
  // GetMessage returns 0 on WM_QUIT and -1 on error; both end the pump.
  while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
    TranslateMessage(&msg);
    DispatchMessageW(&msg);
  }
  UnhookWindowsHookEx(g_hook);
  g_hook = nullptr;
  g_hook_thread_id.store(0, std::memory_order_release);
}

}  // namespace

int ringx_hook_start(RingxKeyCallback callback) {
  g_callback.store(callback, std::memory_order_release);
  if (g_hook_thread_id.load(std::memory_order_acquire) != 0) {
    return 0;  // already running; the new callback was swapped in above
  }
  // A previous thread can have exited on its own (hook install failure)
  // while never being joined: assigning to a still-joinable std::thread
  // calls std::terminate, so join any leftover first.
  if (g_thread.joinable()) {
    g_thread.join();
  }
  if (g_ready == nullptr) {
    g_ready = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (g_ready == nullptr) return -1;
  }
  ResetEvent(g_ready);
  g_hook = nullptr;
  g_thread = std::thread(HookThreadMain);
  // Handshake: wait (bounded) for the install outcome instead of guessing
  // from a thread id that the old code published BEFORE installing the
  // hook — start() could report success with no hook installed at all
  // (issue #3 (iii)5).
  if (WaitForSingleObject(g_ready, 200) != WAIT_OBJECT_0) {
    return -1;
  }
  return g_hook != nullptr ? 0 : -1;
}

void ringx_hook_stop(void) {
  if (g_hook_thread_id.load(std::memory_order_acquire) != 0) {
    PostThreadMessageW(g_hook_thread_id.load(), WM_QUIT, 0, 0);
  }
  // Join whenever a thread object is still holding one - the thread may
  // already be finished (error path) and leaving it joinable would risk
  // std::terminate on the next start.
  if (g_thread.joinable()) {
    g_thread.join();
  }
  g_callback.store(nullptr, std::memory_order_release);
}
