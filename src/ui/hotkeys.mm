// ---------------------------------------------------------------------------
// Global and window-scoped hotkeys
//
// The Windows build's tray.cpp, the hotkey half. These are what make a router
// usable while it is out of sight: mute a block or start a session from inside
// whatever you are actually doing. There is nothing on screen to confirm it
// worked, so each one answers with a tone.
//
// Keys are stored as Windows virtual-key codes with HK_* modifiers, as the
// Windows build writes them, so one document means the same keys on both. They
// become macOS key codes (kVK_*) only here, where they are registered or
// matched.
//
// Global keys are Carbon's RegisterEventHotKey, which is still the one way an
// application takes a key from the whole system without being granted
// Accessibility access. Window keys are an NSEvent local monitor, which only
// ever sees keys pressed while a FastRoute window is in front - exactly what
// a window key is.
// ---------------------------------------------------------------------------
#include "app.h"
#include "controls.h"
#include "keys.h"
#import <Carbon/Carbon.h>
#include <set>
#include <utility>
#include <vector>

// ---------------------------------------------------------------------------
// Key codes
//
// The letters, digits and punctuation are mapped by position on an ANSI
// keyboard, which is what kVK_ANSI_* means. The keys a PC keyboard has and a
// Mac one names differently go where Apple's extended keyboard puts them:
// Insert is Help, Print Screen, Scroll Lock and Pause are F13, F14 and F15,
// and Num Lock is the keypad's Clear.
// ---------------------------------------------------------------------------

struct VkMap { int vk; int mac; };
static const VkMap kVkMap[] = {
    { 'A', kVK_ANSI_A }, { 'B', kVK_ANSI_B }, { 'C', kVK_ANSI_C }, { 'D', kVK_ANSI_D },
    { 'E', kVK_ANSI_E }, { 'F', kVK_ANSI_F }, { 'G', kVK_ANSI_G }, { 'H', kVK_ANSI_H },
    { 'I', kVK_ANSI_I }, { 'J', kVK_ANSI_J }, { 'K', kVK_ANSI_K }, { 'L', kVK_ANSI_L },
    { 'M', kVK_ANSI_M }, { 'N', kVK_ANSI_N }, { 'O', kVK_ANSI_O }, { 'P', kVK_ANSI_P },
    { 'Q', kVK_ANSI_Q }, { 'R', kVK_ANSI_R }, { 'S', kVK_ANSI_S }, { 'T', kVK_ANSI_T },
    { 'U', kVK_ANSI_U }, { 'V', kVK_ANSI_V }, { 'W', kVK_ANSI_W }, { 'X', kVK_ANSI_X },
    { 'Y', kVK_ANSI_Y }, { 'Z', kVK_ANSI_Z },
    { '0', kVK_ANSI_0 }, { '1', kVK_ANSI_1 }, { '2', kVK_ANSI_2 }, { '3', kVK_ANSI_3 },
    { '4', kVK_ANSI_4 }, { '5', kVK_ANSI_5 }, { '6', kVK_ANSI_6 }, { '7', kVK_ANSI_7 },
    { '8', kVK_ANSI_8 }, { '9', kVK_ANSI_9 },

    { VK_F1,      kVK_F1 },  { VK_F1 + 1,  kVK_F2 },  { VK_F1 + 2,  kVK_F3 },
    { VK_F1 + 3,  kVK_F4 },  { VK_F1 + 4,  kVK_F5 },  { VK_F1 + 5,  kVK_F6 },
    { VK_F1 + 6,  kVK_F7 },  { VK_F1 + 7,  kVK_F8 },  { VK_F1 + 8,  kVK_F9 },
    { VK_F1 + 9,  kVK_F10 }, { VK_F1 + 10, kVK_F11 }, { VK_F1 + 11, kVK_F12 },
    { VK_F1 + 12, kVK_F13 }, { VK_F1 + 13, kVK_F14 }, { VK_F1 + 14, kVK_F15 },
    { VK_F1 + 15, kVK_F16 }, { VK_F1 + 16, kVK_F17 }, { VK_F1 + 17, kVK_F18 },
    { VK_F1 + 18, kVK_F19 }, { VK_F1 + 19, kVK_F20 },

    { VK_LEFT,  kVK_LeftArrow },  { VK_RIGHT, kVK_RightArrow },
    { VK_UP,    kVK_UpArrow },    { VK_DOWN,  kVK_DownArrow },
    { VK_HOME,  kVK_Home },       { VK_END,   kVK_End },
    { VK_PRIOR, kVK_PageUp },     { VK_NEXT,  kVK_PageDown },
    { VK_RETURN, kVK_Return },    { VK_TAB,   kVK_Tab },
    { VK_SPACE,  kVK_Space },     { VK_ESCAPE, kVK_Escape },
    // The key above Return is Backspace to Windows and Delete to a Mac; the
    // key Windows calls Delete is the Mac's Forward Delete.
    { VK_BACK,   kVK_Delete },    { VK_DELETE, kVK_ForwardDelete },
    { VK_INSERT, kVK_Help },
    { VK_SNAPSHOT, kVK_F13 },     { VK_SCROLL, kVK_F14 },  { VK_PAUSE, kVK_F15 },

    { VK_NUMPAD0,     kVK_ANSI_Keypad0 }, { VK_NUMPAD0 + 1, kVK_ANSI_Keypad1 },
    { VK_NUMPAD0 + 2, kVK_ANSI_Keypad2 }, { VK_NUMPAD0 + 3, kVK_ANSI_Keypad3 },
    { VK_NUMPAD0 + 4, kVK_ANSI_Keypad4 }, { VK_NUMPAD0 + 5, kVK_ANSI_Keypad5 },
    { VK_NUMPAD0 + 6, kVK_ANSI_Keypad6 }, { VK_NUMPAD0 + 7, kVK_ANSI_Keypad7 },
    { VK_NUMPAD0 + 8, kVK_ANSI_Keypad8 }, { VK_NUMPAD0 + 9, kVK_ANSI_Keypad9 },
    { VK_MULTIPLY, kVK_ANSI_KeypadMultiply }, { VK_ADD,     kVK_ANSI_KeypadPlus },
    { VK_SUBTRACT, kVK_ANSI_KeypadMinus },    { VK_DECIMAL, kVK_ANSI_KeypadDecimal },
    { VK_DIVIDE,   kVK_ANSI_KeypadDivide },   { VK_NUMLOCK, kVK_ANSI_KeypadClear },

    { VK_OEM_1,      kVK_ANSI_Semicolon },    { VK_OEM_PLUS,   kVK_ANSI_Equal },
    { VK_OEM_COMMA,  kVK_ANSI_Comma },        { VK_OEM_MINUS,  kVK_ANSI_Minus },
    { VK_OEM_PERIOD, kVK_ANSI_Period },       { VK_OEM_2,      kVK_ANSI_Slash },
    { VK_OEM_3,      kVK_ANSI_Grave },        { VK_OEM_4,      kVK_ANSI_LeftBracket },
    { VK_OEM_5,      kVK_ANSI_Backslash },    { VK_OEM_6,      kVK_ANSI_RightBracket },
    { VK_OEM_7,      kVK_ANSI_Quote },
    { 0xE2 /* VK_OEM_102, the extra key on an ISO keyboard */, kVK_ISO_Section },
};

int MacKeyCodeForVk(int vk)
{
    for (const VkMap& m : kVkMap)
        if (m.vk == vk) return m.mac;
    return -1;
}

// The reverse, for a key event. The first entry for a Mac key wins, so F13 is
// F13 rather than Print Screen; the keypad's Enter reads as Enter.
static int VkForMacKeyCode(int mac)
{
    if (mac == kVK_ANSI_KeypadEnter) return VK_RETURN;
    for (const VkMap& m : kVkMap)
        if (m.mac == mac) return m.vk;
    return 0;
}

static bool IsMediaVk(int vk)
{
    return (vk >= VK_BROWSER_BACK && vk <= VK_BROWSER_HOME) ||
           (vk >= VK_VOLUME_MUTE && vk <= VK_MEDIA_PLAY_PAUSE) ||
           (vk >= 0xB4 && vk <= 0xB7);     // mail, media select, app 1 and 2
}

// Why a key cannot be had on this machine at all, or empty when it can.
static std::wstring WhyNoMacKey(int vk)
{
    if (MacKeyCodeForVk(vk) >= 0) return std::wstring();
    if (IsMediaVk(vk))
        return L"a media key, which macOS keeps for itself and does not let a "
               L"program take as a hotkey";
    return L"a key a Mac keyboard does not have";
}

static int ModsFromFlags(NSEventModifierFlags f)
{
    int m = 0;
    if (f & NSEventModifierFlagControl) m |= HK_CTRL;
    if (f & NSEventModifierFlagOption)  m |= HK_ALT;
    if (f & NSEventModifierFlagShift)   m |= HK_SHIFT;
    if (f & NSEventModifierFlagCommand) m |= HK_WIN;
    return m;
}

bool HotkeyFromEvent(NSEvent* e, int* mods, int* vk)
{
    if (!e || (e.type != NSEventTypeKeyDown && e.type != NSEventTypeKeyUp)) return false;
    const int v = VkForMacKeyCode(e.keyCode);
    if (v == 0) return false;
    if (mods) *mods = ModsFromFlags(e.modifierFlags);
    if (vk) *vk = v;
    return true;
}

static UInt32 CarbonMods(int mods)
{
    UInt32 out = 0;
    if (mods & HK_CTRL)  out |= controlKey;
    if (mods & HK_ALT)   out |= optionKey;
    if (mods & HK_SHIFT) out |= shiftKey;
    if (mods & HK_WIN)   out |= cmdKey;
    return out;
}

// ---------------------------------------------------------------------------
// The tables
// ---------------------------------------------------------------------------

static const OSType kSignature = 'FRte';
static const UInt32 kAppHotkeyId = 1;

// Every hotkey but the show/hide one is rebuilt whenever the document changes,
// so a binding is never left pointing at a block that has moved or gone. Ids
// are handed out from kAppHotkeyId + 1 upwards and mean nothing beyond this
// table.
struct Binding
{
    UInt32 id = 0;
    EventHotKeyRef ref = nullptr;
    int macKey = -1;
    UInt32 macMods = 0;
    int sessionId = 0;
    int blockIndex = -1;   // -1: the binding is the session's own run toggle
    int action = -1;       // -1: enable and disable the block, rather than act
};
static std::vector<Binding> g_bindings;

// The window scoped keys, which are never handed to the system. They are
// matched against key events in the local monitor instead, so they only mean
// anything while a FastRoute window is in front and are invisible to every
// other program. Matched by Mac key code rather than by virtual-key code, so
// that Print Screen stored on Windows and F13 pressed here are the same key.
struct WindowBinding
{
    int mods = 0;
    int macKey = -1;
    int vk = 0;
    int sessionId = 0;
    int blockIndex = -1;
    int action = -1;
};
static std::vector<WindowBinding> g_windowBindings;

static EventHotKeyRef g_appRef = nullptr;
static int  g_appMacKey = -1;
static UInt32 g_appMacMods = 0;

// Which hotkeys are held down now, by id, so that holding one acts once rather
// than repeating - the Mac form of the MOD_NOREPEAT the Windows build used.
static std::set<UInt32> g_down;

static void InstallHotkeyHandler();

// ---------------------------------------------------------------------------
// The show/hide key
// ---------------------------------------------------------------------------

void UnregisterAppHotkey()
{
    if (g_appRef) UnregisterEventHotKey(g_appRef);
    g_appRef = nullptr;
    g_appMacKey = -1;
    g_appMacMods = 0;
}

// True when `h` can be registered at all; `err` says why not.
static bool HotkeyUsable(const Hotkey& h, std::wstring* err)
{
    if (!h.enabled || h.vk == 0) return false;
    if (CarbonMods(h.mods) == 0)
    {
        // A hotkey with no modifier would swallow that key everywhere, in
        // every application. Refuse rather than do that to the machine.
        if (err) *err = L"A global hotkey needs at least one of Control, Option, "
                        L"Shift or Command. Without one it would take that key away "
                        L"from every other program.";
        return false;
    }
    return true;
}

static bool Register(UInt32 id, int macKey, UInt32 macMods, EventHotKeyRef* out)
{
    InstallHotkeyHandler();
    EventHotKeyID hid;
    hid.signature = kSignature;
    hid.id = id;
    EventHotKeyRef ref = nullptr;
    // Exclusive, so that a key another program has already registered the
    // same way is refused rather than shared - which is what lets a clash be
    // reported rather than two programs both acting on one key press.
    OSStatus st = RegisterEventHotKey((UInt32)macKey, macMods, hid,
                                      GetApplicationEventTarget(),
                                      kEventHotKeyExclusive, &ref);
    if (st != noErr || !ref) return false;
    *out = ref;
    return true;
}

bool ApplyAppHotkey(std::wstring* err)
{
    UnregisterAppHotkey();

    const Hotkey& h = g_store.settings.showHide;
    if (!h.enabled || h.vk == 0) return true;
    if (!HotkeyUsable(h, err)) return false;

    const std::wstring why = WhyNoMacKey(h.vk);
    if (!why.empty())
    {
        std::wstring msg = FormatW(L"%s cannot be the show and hide hotkey: it is %s. "
                                   L"Pick a different key in Settings.",
                                   HotkeyText(h).c_str(), why.c_str());
        LogError(msg);
        if (err) *err = msg;
        return false;
    }

    const int macKey = MacKeyCodeForVk(h.vk);
    const UInt32 macMods = CarbonMods(h.mods);
    if (!Register(kAppHotkeyId, macKey, macMods, &g_appRef))
    {
        std::wstring msg = FormatW(
            L"%s could not be registered as a global hotkey. Another program is "
            L"probably already using it. Pick a different key in Settings, or "
            L"FastRoute can only be hidden and shown from its own window and the "
            L"menu bar.",
            HotkeyText(h).c_str());
        LogError(msg);
        if (err) *err = msg;
        return false;
    }
    g_appMacKey = macKey;
    g_appMacMods = macMods;
    // An item key that was refused because it was this one may now be free,
    // and one that is now this one has to give way.
    RefreshItemHotkeys();
    return true;
}

// ---------------------------------------------------------------------------
// Session and block hotkeys
// ---------------------------------------------------------------------------

void ClearItemHotkeys()
{
    for (const Binding& b : g_bindings)
        if (b.ref) UnregisterEventHotKey(b.ref);
    g_bindings.clear();
    g_windowBindings.clear();
    // A key held while its binding was replaced never sends its release to
    // the new registration, so without this its id would stay "down" and the
    // next press would be swallowed as a repeat - every other press of a
    // session or block key, since firing one is what rebuilds the table.
    // Ids are handed out afresh below anyway.
    g_down.clear();
}

void RefreshItemHotkeys()
{
    ClearItemHotkeys();

    UInt32 next = kAppHotkeyId + 1;
    std::wstring clashes;

    auto clash = [&](const Hotkey& h, const std::wstring& what, const std::wstring& why) {
        clashes += FormatW(L"\n    %s, for %s", HotkeyText(h).c_str(), what.c_str());
        if (!why.empty()) clashes += L" (" + why + L")";
    };

    auto take = [&](const Hotkey& h, int sessionId, int blockIndex, int action,
                    const std::wstring& what) {
        if (!HotkeyUsable(h, nullptr)) return;

        // A key the Mac has no code for - a media key above all - cannot be
        // registered or matched, and is said so rather than silently ignored.
        const std::wstring why = WhyNoMacKey(h.vk);
        if (!why.empty()) { clash(h, what, why); return; }
        const int macKey = MacKeyCodeForVk(h.vk);

        // A window key is never handed to the system, so nothing outside
        // FastRoute can refuse it. It can still collide with another window
        // key here though, and the first match is the one that would fire, so
        // the second is reported rather than left to quietly do nothing.
        if (!h.global)
        {
            for (const WindowBinding& e : g_windowBindings)
                if (e.mods == h.mods && e.macKey == macKey)
                {
                    clash(h, what, std::wstring());
                    return;
                }
            WindowBinding w;
            w.mods = h.mods;
            w.macKey = macKey;
            w.vk = h.vk;
            w.sessionId = sessionId;
            w.blockIndex = blockIndex;
            w.action = action;
            g_windowBindings.push_back(w);
            return;
        }

        // Carbon refuses an exclusive key that is already registered, but a
        // clash inside FastRoute is checked here as well, so that it is
        // reported the same way whatever the system decides.
        const UInt32 macMods = CarbonMods(h.mods);
        bool taken = (g_appRef && g_appMacKey == macKey && g_appMacMods == macMods);
        for (const Binding& e : g_bindings)
            if (e.macKey == macKey && e.macMods == macMods) taken = true;

        Binding b;
        b.id = next;
        b.macKey = macKey;
        b.macMods = macMods;
        b.sessionId = sessionId;
        b.blockIndex = blockIndex;
        b.action = action;
        if (taken || !Register(b.id, macKey, macMods, &b.ref))
        {
            // Another program, or another block here, already has it. Said
            // once at the end rather than a message per key.
            clash(h, what, std::wstring());
            return;
        }
        g_bindings.push_back(b);
        ++next;
    };

    for (const Session& s : g_store.sessions)
    {
        take(s.hotkey, s.id, -1, -1, FormatW(L"running %s", s.name.c_str()));

        // A block action is done to a running graph and there has never been
        // anything for it to do while the session is stopped - it answered
        // with the low tone and changed nothing. So it is only registered
        // while that session runs, which leaves the key to another session's
        // action, and to every other program, the rest of the time. One key
        // can therefore mean "save the buffer" in every session there is.
        //
        // A block's own on/off key is deliberately not treated this way.
        // Turning a block off is an edit to the document rather than something
        // done to the graph, and it means what it means whether or not the
        // session is running.
        const bool running = SessionRunning(s.id);

        for (size_t i = 0; i < s.blocks.size(); ++i)
        {
            const Block& blk = s.blocks[i];
            take(blk.hotkey, s.id, (int)i, -1,
                 FormatW(L"the %s block in %s", blk.TypeName().c_str(),
                         s.name.c_str()));

            if (!running) continue;
            for (int a : BlockActionsFor(blk.typeId))
                take(blk.actionKey[a], s.id, (int)i, a,
                     FormatW(L"%s on the %s block in %s", BlockActionName(a),
                             blk.TypeName().c_str(), s.name.c_str()));
        }
    }

    // Said when it changes, not every time the table is rebuilt. The table is
    // rebuilt on every session start and stop, and a key some other program
    // holds for good would otherwise write the same entry into the log every
    // time a session was run.
    static std::wstring g_saidClashes;
    if (clashes != g_saidClashes)
    {
        g_saidClashes = clashes;
        if (!clashes.empty())
            LogError(L"These hotkeys are not in use. A global one is most likely "
                     L"already taken by another program; a window one is already "
                     L"used by something else in FastRoute:" + clashes);
    }
}

// Acts on a binding. False if it no longer points at anything, which can only
// happen if the document changed without the table being rebuilt.
static bool FireBinding(int sessionId, int blockIndex, int action)
{
    Session* s = g_store.ById(sessionId);
    if (!s) return false;

    if (blockIndex < 0)
    {
        if (SessionRunning(s->id))
        {
            StopSession(s->id);
            HotkeyTone(false);
            return true;
        }
        // A failure here must not put a modal box in front of whatever the
        // user is actually doing; it goes to the error log, and the low tone
        // says the session is not running.
        std::wstring err;
        const bool ok = StartSessionSilently(s->id, &err);
        if (!ok)
            LogError(FormatW(L"%s did not start: %s", s->name.c_str(),
                             err.empty() ? L"no reason given." : err.c_str()));
        HotkeyTone(ok);
        return true;
    }

    if ((size_t)blockIndex >= s->blocks.size()) return false;

    // An action is done to the running graph and changes nothing that is kept,
    // so it never touches the document and never saves. Pressed while the
    // session is stopped there is nothing to act on, and the low tone says so.
    if (action >= 0)
    {
        const bool ok = PerformBlockAction(s->id, blockIndex, action);
        HotkeyTone(ok);
        if (ok) RefreshSessionWindow(s->id);
        return true;
    }

    const int id = s->id;
    Block& block = s->blocks[(size_t)blockIndex];
    block.enabled = !block.enabled;
    const bool on = block.enabled;

    SaveStore(nil);              // errors to the log: nothing to put a box on
    ApplyLiveEditQuiet(id);
    RefreshSessionWindow(id);
    RefreshMainList();
    HotkeyTone(on);
    return true;
}

// ---------------------------------------------------------------------------
// Carbon's side
// ---------------------------------------------------------------------------

static OSStatus OnHotkey(EventHandlerCallRef, EventRef ev, void*)
{
    EventHotKeyID hid;
    if (GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, nullptr,
                          sizeof(hid), nullptr, &hid) != noErr)
        return eventNotHandledErr;
    if (hid.signature != kSignature) return eventNotHandledErr;

    if (GetEventKind(ev) == kEventHotKeyReleased)
    {
        g_down.erase(hid.id);
        return noErr;
    }
    // Held down: once, not a flicker.
    if (!g_down.insert(hid.id).second) return noErr;

    // Nothing while a modal dialog is up. Hiding would take the dialog with
    // it and leave the application stuck in a modal loop nobody can see; and
    // a block switched on or off under its own open parameters dialog would
    // be switched back when the dialog's copy was written out. The low tone
    // says the key was heard and not acted on.
    if (NSApp.modalWindow)
    {
        HotkeyTone(false);
        return noErr;
    }

    if (hid.id == kAppHotkeyId)
    {
        ToggleTray();
        return noErr;
    }
    for (const Binding& b : g_bindings)
        if (b.id == hid.id)
        {
            // By value. Firing this can start or stop a session, and that
            // rebuilds the very table the reference points into.
            const int sessionId = b.sessionId, blockIndex = b.blockIndex,
                      action = b.action;
            FireBinding(sessionId, blockIndex, action);
            return noErr;
        }
    return eventNotHandledErr;
}

static void InstallHotkeyHandler()
{
    static bool installed = false;
    if (installed) return;
    installed = true;
    const EventTypeSpec kinds[] = {
        { kEventClassKeyboard, kEventHotKeyPressed },
        { kEventClassKeyboard, kEventHotKeyReleased },
    };
    InstallApplicationEventHandler(NewEventHandlerUPP(OnHotkey), 2, kinds,
                                   nullptr, nullptr);
}

// ---------------------------------------------------------------------------
// Window scoped hotkeys
//
// Matched in a local event monitor rather than registered with the system.
// That is the whole point of them: the key means this only while FastRoute is
// in front, and is left alone everywhere else. A local monitor sees the key
// before the menus and the focused control do, which is what lets a window
// key beat a control's own handling, as the Windows message loop did.
// ---------------------------------------------------------------------------

static bool IsArrowOrNavigation(int macKey)
{
    switch (macKey)
    {
    case kVK_LeftArrow: case kVK_RightArrow: case kVK_UpArrow: case kVK_DownArrow:
    case kVK_Home: case kVK_End: case kVK_PageUp: case kVK_PageDown:
    case kVK_Delete: case kVK_ForwardDelete:
        return true;
    }
    return false;
}

// The editing keys every Mac text field is expected to have. A window hotkey
// is allowed to be anything, but while the caret is in a text field these
// have to keep meaning what they mean everywhere else - a router that eats
// Command-V in its own file name field would be its own bug report. Command
// with A, C, V, X, Z (and Y); and moving or selecting by Command, Option and
// Shift with the arrows, Home and End, and deleting by word or line.
static bool ShadowsTextEditing(int mods, int macKey)
{
    if (mods & HK_CTRL) return false;
    if ((mods & HK_WIN) && !(mods & HK_ALT))
    {
        switch (macKey)
        {
        case kVK_ANSI_A: case kVK_ANSI_C: case kVK_ANSI_V: case kVK_ANSI_X:
        case kVK_ANSI_Z: case kVK_ANSI_Y:
            return true;
        }
    }
    return IsArrowOrNavigation(macKey);
}

static bool FocusIsTextField(NSWindow* w)
{
    NSResponder* r = w.firstResponder;
    // An NSTextField being edited hands the keys to its window's field editor,
    // which is an NSTextView, so this catches both.
    if ([r isKindOfClass:[NSTextView class]]) return ((NSTextView*)r).isEditable;
    if ([r isKindOfClass:[NSTextField class]]) return ((NSTextField*)r).isEditable;
    return false;
}

static NSEvent* HandleWindowKey(NSEvent* e)
{
    NSWindow* w = NSApp.keyWindow;
    if (!w) return e;

    // Not while a modal dialog is up. On Windows a dialog ran its own message
    // loop and the main loop that read these keys never saw the key at all;
    // here that has to be said, or a block's key could change the document
    // underneath the dialog that is editing it.
    if (NSApp.modalWindow) return e;

    const int mods = ModsFromFlags(e.modifierFlags);
    const int macKey = e.keyCode;

    if (!g_windowBindings.empty() && mods != 0)
    {
        for (const WindowBinding& b : g_windowBindings)
        {
            if (b.mods != mods || b.macKey != macKey) continue;
            if (ShadowsTextEditing(mods, macKey) && FocusIsTextField(w)) return e;
            // A key held down acts once rather than repeating, the same as the
            // global ones. The repeat is swallowed rather than passed on, so
            // holding a window key does not start doing something else.
            if (e.isARepeat) return nil;
            const int sessionId = b.sessionId, blockIndex = b.blockIndex,
                      action = b.action;
            FireBinding(sessionId, blockIndex, action);
            return nil;
        }
    }

    // Command-Y is Redo as well as Shift-Command-Z, as Ctrl+Y was on Windows.
    // It cannot be a second menu item (a hidden item takes no key), so it is
    // sent from here, to whatever answers redo: in the key window.
    if (mods == HK_WIN && macKey == kVK_ANSI_Y)
    {
        if ([NSApp sendAction:@selector(redo:) to:nil from:nil]) return nil;
    }
    return e;
}

void InstallWindowHotkeyMonitor()
{
    static id monitor = nil;
    if (monitor) return;
    monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                    handler:^NSEvent*(NSEvent* e) {
        return HandleWindowKey(e);
    }];
    InstallHotkeyHandler();
}
