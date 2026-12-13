// The document model: key names, hotkey text, FormatW's Windows dialect, the
// session round trip, and paths. No audio, no windows.
#include "harness.h"
#include "model.h"
#include "keys.h"
#include "json.h"

void RunTests()
{
    // FormatW reads %s as a wide string, as MSVC does.
    CHECK_EQ_W(FormatW(L"%s and %d", L"Mic", 3), L"Mic and 3");
    CHECK_EQ_W(FormatW(L"%-6s|", L"ab"), L"ab    |");
    CHECK_EQ_W(FormatW(L"%hs", "narrow"), L"narrow");
    CHECK_EQ_W(FormatW(L"100%% %c", L'x'), L"100% x");
    CHECK_EQ_W(FormatW(L"%s", L"é中"), L"é中");

    // UTF-8 round trip, including a character outside the BMP.
    std::wstring w = L"Café \U0001F3B5";
    CHECK_EQ_W(Wide(Utf8(w)), w);

    // Keys: every name that is written can be read back.
    for (int vk = 1; vk < 256; ++vk)
    {
        std::wstring n = KeyName(vk);
        if (n.compare(0, 4, L"key ") == 0) continue;
        CHECK(KeyFromName(n) == vk);
    }
    CHECK(KeyFromName(L"left") == VK_LEFT);
    CHECK(KeyFromName(L"Forward Delete") == VK_DELETE);
    CHECK(KeyFromName(L"nonsense") == 0);
    Hotkey h{ true, HK_WIN | HK_ALT | HK_SHIFT, 'R' };
    CHECK_EQ_W(HotkeyText(h), L"Option+Shift+Command+R");

    // A session survives being written out and read back.
    Session s;
    s.name = L"Test é";
    Block b;
    b.typeId = BT_FX_COMP;
    b.compRatio = 8;
    b.label = L"Squash";
    s.blocks.push_back(b);
    Session back;
    std::wstring err;
    CHECK(SessionFromText(SessionToText(s), back, &err));
    CHECK_EQ_W(back.name, s.name);
    CHECK(back.blocks.size() == 1 && back.blocks[0].compRatio == 8);

    // Resume at startup: the flags round trip, an old document reads as off,
    // and an exported session never carries "it was running" to another
    // machine's next launch.
    {
        Session r;
        r.name = L"Resume";
        Block g;
        g.typeId = BT_EFFECT_GAIN;
        r.blocks.push_back(g);      // an import of no blocks at all is refused
        r.resumeRunning = true;
        r.wasRunning = true;
        CHECK(StartsAtLaunch(r));
        CHECK_EQ_W(StartupText(r), L"If it was running");
        Session in;
        std::wstring e2;
        CHECK(SessionFromText(SessionToText(r), in, &e2));
        CHECK(in.resumeRunning);
        CHECK(!in.wasRunning);
        CHECK(!StartsAtLaunch(in));

        Session plain;
        CHECK(SessionToText(plain).find(L"resumeRunning") == std::wstring::npos);
        CHECK(SessionToText(plain).find(L"wasRunning") == std::wstring::npos);
        CHECK(!StartsAtLaunch(plain));
        plain.autoRun = true;
        CHECK(StartsAtLaunch(plain));
        CHECK_EQ_W(StartupText(plain), L"At startup");
        r.wasRunning = false;
        CHECK(!StartsAtLaunch(r));
    }

    // Recording folders: blank is ~/Music/FastRoute, relative is beside the document.
    CHECK_EQ_W(ResolveRecordFolder(L""), MusicDir() + L"/FastRoute");
    CHECK_EQ_W(ResolveRecordFolder(L"~/x/../y/"), HomeDir() + L"/y");
    CHECK_EQ_W(ResolveRecordFolder(L"Recordings"), ConfigDir() + L"/Recordings");
}
