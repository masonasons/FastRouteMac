#include "harness.h"
#include <cstdio>

int g_failures = 0;
int g_checks = 0;

// The UI layer's message boxes, for a process that has no UI: printed, and
// logged as the real ones are.
void ErrorBox(WindowHandle, const std::wstring& msg)
{
    LogError(msg);
    std::fprintf(stderr, "[error box] %s\n", Utf8(msg).c_str());
}
void InfoBox(WindowHandle, const std::wstring& msg)
{
    std::fprintf(stderr, "[info box] %s\n", Utf8(msg).c_str());
}

int main()
{
    RunTests();
    std::printf("%d checks, %d failed\n", g_checks, g_failures);
    return g_failures ? 1 : 0;
}
