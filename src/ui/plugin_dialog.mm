#include "app.h"
#include "ui/block_live.h"
#include "plugins/plugins.h"

#include <algorithm>
#include <memory>

// ---------------------------------------------------------------------------
// A plugin block's parameters, and the plugin's own editor
//
// The parameter list is the point of this window. A plugin's own window is a
// picture of knobs: usable if you can see it, and nothing at all if you cannot.
// So every parameter the plugin declares is listed as text, with its value
// spelled the way the plugin spells it, and edited with a slider or a popup
// like any other setting in FastRoute. The editor is a button under it, for
// the parts of a plugin its parameter list does not describe.
//
// It is a live window like every other block's (block_dialogs.mm): a change is
// written into the block, saved and pushed into the running session as it is
// made, and Command-Z takes it back. The window loads its own copy of the
// plugin rather than reaching into the one the audio graph is running - that
// is what it asks for ParamText, and what the plugin's editor is attached to -
// and the block's parameter values are read out of that copy. The running
// graph hears them through the block, by the same path as any other change,
// which keeps the audio thread out of a window's lifetime.
//
// The plugin's own editor knows nothing of FastRoute, so while it is open its
// copy of the plugin is looked at four times a second, and whatever the knobs
// have changed is taken into the block the same way.
// ---------------------------------------------------------------------------

namespace {

const int kSliderRange = 1000;

}   // namespace

// The window the plugin's editor sits in. Escape closes it, wherever the
// focus is inside the plugin's view: plugin views swallow keys, so Escape is
// caught before the view sees it.
@interface FRPluginEditorWindow : NSWindow
@end

@implementation FRPluginEditorWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)sendEvent:(NSEvent*)e
{
    if (e.type == NSEventTypeKeyDown && e.keyCode == 53 /* Escape */ &&
        (e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == 0)
    {
        [self performClose:nil];
        return;
    }
    [super sendEvent:e];
}
@end

// Everything the window keeps between events and across rebuilds: its own
// instance of the plugin, what each parameter was last seen at, and the
// controls of the current build that change with the selected parameter.
@interface FRPluginDialog : NSObject <NSWindowDelegate>
{
@public
    std::unique_ptr<PluginInstance> plugin;
    std::vector<PlugParam> params;
    // Each parameter's value when the window last looked, in `params` order.
    // A difference is a change made somewhere other than these controls -
    // which, while the editor is open, means the plugin's own knobs.
    std::vector<double> seen;
    // Each parameter's value as the block last put it there or took it out,
    // in `params` order: what "unchanged" means when the block is read.
    std::vector<double> base;
    std::wstring loadError;
    std::wstring plugName;
}
@property (nonatomic, weak) FRBlockWindow* owner;
@property (nonatomic, strong) FRList* list;
@property (nonatomic, strong) FRSlider* slider;
@property (nonatomic, strong) NSPopUpButton* choice;
@property (nonatomic, strong) NSTextField* valueLabel;
@property (nonatomic, strong) FRPluginEditorWindow* editor;
@property (nonatomic, strong) NSTimer* poll;
// Set while the controls are being filled from the plugin, so that putting a
// value into the slider is not mistaken for the user moving it.
@property (nonatomic) BOOL syncing;
@end

@implementation FRPluginDialog

- (FRDialog*)dialog { return self.owner.dialog; }

- (void)rememberValues
{
    seen.clear();
    if (!plugin) return;
    for (const PlugParam& p : params) seen.push_back(plugin->GetParam(p.id));
}

// The instance as the block has it: every parameter at its default, and then
// the block's values over the top - which is what a freshly loaded copy of the
// plugin given this block would hold, and so what the running graph holds.
- (void)takeValuesFrom:(const Block&)b defaultsFirst:(bool)defaults
{
    if (!plugin) return;
    if (defaults)
        for (const PlugParam& p : params) plugin->SetParam(p.id, p.defaultValue);
    for (const auto& kv : b.plugParams) plugin->SetParam(kv.first, kv.second);
    [self rememberValues];
    base = seen;
}

- (void)load:(const Block&)b
{
    plugName = b.plugName;
    PluginDesc d;
    d.format = PlugFormatFromInt(b.plugFormat);
    d.path = b.plugPath;
    d.uid = b.plugUid;
    d.name = b.plugName;

    std::wstring err;
    plugin = LoadPlugin(d, &err);
    if (!plugin)
    {
        loadError = err;
        if (!err.empty()) LogError(err);
        return;
    }
    // A plugin has to be running before it will answer about its parameters
    // in any useful way, so it is started here at the rate the session would
    // use. Nothing is fed through it.
    std::wstring startErr;
    if (!plugin->Start(kDefaultRate, kMaxRenderBlock, &startErr))
        LogError(FormatW(L"%s would not start for its parameters window. %s",
                         d.name.c_str(), startErr.c_str()));
    params = plugin->Params();
    // Whatever the block last had is put back before anything is shown, so
    // the list reads as the settings rather than as the defaults.
    [self takeValuesFrom:b defaultsFirst:false];
}

- (void)unload
{
    [self closeEditor];
    if (plugin) plugin->Stop();
    plugin.reset();
}

- (NSInteger)selected
{
    const NSInteger sel = self.list.selectedRow;
    if (sel < 0 || (size_t)sel >= params.size() || !plugin) return -1;
    return sel;
}

- (NSString*)rowText:(size_t)i
{
    const PlugParam& p = params[i];
    const double v = plugin ? plugin->GetParam(p.id) : p.defaultValue;
    const std::wstring text = plugin ? plugin->ParamText(p.id, v) : FormatW(L"%.3f", v);
    return NS(FormatW(L"%s: %s", p.name.c_str(), text.c_str()));
}

- (void)fillList
{
    NSMutableArray* rows = [NSMutableArray array];
    for (size_t i = 0; i < params.size(); ++i) [rows addObject:[self rowText:i]];
    const NSInteger keep = self.list.selectedRow;
    self.list.items = rows;
    if (rows.count)
        self.list.selectedRow = (keep >= 0 && keep < (NSInteger)rows.count) ? keep : 0;
}

- (double)valueAtSlider:(int)pos param:(const PlugParam&)p
{
    return p.minValue + (p.maxValue - p.minValue) * (double)pos / (double)kSliderRange;
}

// Shows the right control for whichever parameter is selected: a popup for a
// choice, a slider for a quantity. The other is hidden rather than left there,
// so tabbing never lands on a control that does nothing.
- (void)syncValueControls
{
    const NSInteger sel = [self selected];
    self.syncing = YES;
    if (sel < 0)
    {
        self.slider.hidden = YES;
        self.choice.hidden = YES;
        [self.slider setReadoutText:params.empty() && plugin ? @"none" : @""];
        self.syncing = NO;
        return;
    }

    const PlugParam& p = params[(size_t)sel];
    const double v = plugin->GetParam(p.id);
    NSString* label = NS(FormatW(L"Value of %s:", p.name.c_str()));
    self.valueLabel.stringValue = label;
    NSString* spoken = NS(FormatW(L"Value of %s", p.name.c_str()));
    self.slider.accessibilityLabel = spoken;
    self.choice.accessibilityLabel = spoken;

    if (p.stepped && p.steps > 0 && p.steps <= 64)
    {
        self.slider.hidden = YES;
        self.choice.hidden = NO;
        [self.choice removeAllItems];
        for (int k = 0; k <= p.steps; ++k)
        {
            const double step = p.minValue + (p.maxValue - p.minValue) * (double)k / (double)p.steps;
            // One at a time: addItemWithTitle would fold two steps the plugin
            // happens to spell the same way into one.
            [self.choice.menu addItemWithTitle:NS(plugin->ParamText(p.id, step))
                                        action:nil keyEquivalent:@""];
        }
        const double span = p.maxValue - p.minValue;
        int at = span > 0.0 ? (int)((v - p.minValue) / span * (double)p.steps + 0.5) : 0;
        at = std::max(0, std::min(at, p.steps));
        [self.choice selectItemAtIndex:at];
        [self.slider setReadoutText:NS(plugin->ParamText(p.id, v))];
        self.syncing = NO;
        return;
    }

    self.choice.hidden = YES;
    self.slider.hidden = NO;
    const double span = p.maxValue - p.minValue;
    int pos = span > 0.0 ? (int)((v - p.minValue) / span * kSliderRange + 0.5) : 0;
    pos = std::max(0, std::min(pos, kSliderRange));
    self.slider.value = pos;
    // The plugin's own spelling of the value - "-6.0 dB", "Low pass" - is what
    // the slider reports, not the position of the thumb along its 1000 steps.
    [self.slider setReadoutText:NS(plugin->ParamText(p.id, v))];
    self.syncing = NO;
}

// The slider or the popup, into the plugin. The window hears of the change
// from the slider itself; the popup is this object's, so it says so.
- (void)applyFromControls
{
    if (self.syncing) return;
    const NSInteger sel = [self selected];
    if (sel < 0) return;
    const PlugParam& p = params[(size_t)sel];
    double v = p.defaultValue;

    if (!self.choice.hidden)
    {
        const NSInteger at = self.choice.indexOfSelectedItem;
        if (at < 0 || p.steps <= 0) return;
        v = p.minValue + (p.maxValue - p.minValue) * (double)at / (double)p.steps;
    }
    else
    {
        v = [self valueAtSlider:self.slider.value param:p];
    }

    plugin->SetParam(p.id, v);
    if ((size_t)sel < seen.size()) seen[(size_t)sel] = plugin->GetParam(p.id);
    [self.slider setReadoutText:NS(plugin->ParamText(p.id, v))];
    [self.list setText:[self rowText:(size_t)sel] row:sel];
}

- (void)choiceChanged:(id)sender
{
    (void)sender;
    [self applyFromControls];
    [self.dialog noteChange];
}

- (void)resetToDefaults
{
    if (!plugin) return;
    for (const PlugParam& p : params) plugin->SetParam(p.id, p.defaultValue);
    [self rememberValues];
    [self fillList];
    [self syncValueControls];
    [self.dialog.window makeFirstResponder:self.list.table];
    [self.dialog noteChange];
}

// Every parameter, out of the plugin and into the block. The plugin's own
// editor may have changed things these controls never saw, so everything is
// read rather than only what was touched here. A plugin that would not load
// leaves the block's values exactly as they were: they are what makes it work
// again when the plugin comes back.
//
// Values that are just as the block left them are not written at all. A block
// that has never had its values taken out holds none, and moving through the
// list sets the slider from code, which the window hears as a change: writing
// every default in then would be an undo step that changes nothing.
- (void)readInto:(Block&)e
{
    if (!plugin) return;
    std::vector<double> now;
    for (const PlugParam& p : params) now.push_back(plugin->GetParam(p.id));
    if (now == base) return;
    base = now;
    e.plugParams.clear();
    for (size_t i = 0; i < params.size(); ++i) e.plugParams.push_back({ params[i].id, now[i] });
}

// --- the editor window -----------------------------------------------------

// What the plugin's own knobs have done since the window last looked: shown
// in the list, and taken into the block as a change of its own.
- (void)pollEditor
{
    if (!plugin || seen.size() != params.size()) return;
    bool changed = false;
    for (size_t i = 0; i < params.size(); ++i)
    {
        const double v = plugin->GetParam(params[i].id);
        if (v == seen[i]) continue;
        seen[i] = v;
        changed = true;
        [self.list setText:[self rowText:i] row:(NSInteger)i];
    }
    if (!changed) return;
    if ([self selected] >= 0) [self syncValueControls];

    FRBlockWindow* w = self.owner;
    if (!w) return;
    // Anything pending from the window's own controls goes in first, so the
    // two are not folded into one undo.
    [w.dialog flushChange];
    Block cur;
    if (![w current:&cur]) return;
    [self readInto:cur];
    [w commit:cur named:@"Plugin Window"];
}

- (void)openEditor
{
    if (!plugin) return;
    if (self.editor) { [self.editor makeKeyAndOrderFront:nil]; return; }
    if (!plugin->HasEditor())
    {
        [self.owner tell:L"This plugin has no editor of its own. Its parameters are "
                         L"all in the list."];
        return;
    }

    FRPluginEditorWindow* win = [[FRPluginEditorWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 640, 400)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    win.releasedWhenClosed = NO;
    win.title = NS(plugName + L" - FastRoute");
    win.delegate = self;
    // The plugin's view is attached to a plain view of our own, so that the
    // window's content view stays ours to size.
    NSView* host = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 400)];
    win.contentView = host;

    int w = 640, h = 400;
    std::wstring err;
    if (!plugin->OpenEditor((__bridge WindowHandle)host, &w, &h, &err))
    {
        [self.owner tell:err.empty() ? std::wstring(L"The plugin's editor would not open.")
                                     : err];
        return;
    }
    // The plugin says how big it wants to be; the window is sized around that
    // rather than the other way round.
    if (w < 50) w = 50;
    if (h < 50) h = 50;
    [win setContentSize:NSMakeSize(w, h)];
    [host setFrameSize:NSMakeSize(w, h)];
    NSRect df = self.dialog.window.frame;
    [win setFrameTopLeftPoint:NSMakePoint(NSMaxX(df) + 12, NSMaxY(df))];
    [win makeKeyAndOrderFront:nil];
    self.editor = win;

    [self rememberValues];
    __weak FRPluginDialog* weak = self;
    self.poll = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer* t) {
        (void)t;
        [weak pollEditor];
    }];
    [[NSRunLoop currentRunLoop] addTimer:self.poll forMode:NSRunLoopCommonModes];
}

// Closes the editor window, telling the plugin to let go first. Whatever the
// knobs did since the last look is taken in before they go.
- (void)closeEditor
{
    if (!self.editor) return;
    [self pollEditor];
    [self.poll invalidate];
    self.poll = nil;
    FRPluginEditorWindow* win = self.editor;
    self.editor = nil;
    win.delegate = nil;
    if (plugin) plugin->CloseEditor();
    [win orderOut:nil];
    [win close];
}

- (BOOL)windowShouldClose:(NSWindow*)sender
{
    // The plugin is told to let go before the window it is sitting in
    // disappears, not after.
    if (sender == self.editor)
    {
        [self closeEditor];
        [self.dialog.window makeKeyAndOrderFront:nil];
        return NO;      // closeEditor has already closed it
    }
    return YES;
}

@end

// ---------------------------------------------------------------------------
// The builder
// ---------------------------------------------------------------------------

FRReadFields BuildPluginParams(FRBlockWindow* w, const Block& b)
{
    FRPluginDialog* me = w.keep;
    if (!me)
    {
        // Loaded once for the window, not once per build: a rebuild after an
        // undo must not tear down the plugin, or its editor with it.
        me = [FRPluginDialog new];
        me.owner = w;
        w.keep = me;
        [me load:b];
        [w onClose:^{ [me unload]; }];
    }
    else
    {
        // Built again from a block that may have been put back by an undo, so
        // the instance - and the editor showing it - is set to match.
        [me takeValuesFrom:b defaultsFirst:true];
    }

    FRDialog* dlg = w.dialog;

    // What this is, or why it is not there.
    if (me->plugin)
    {
        const PluginDesc& pd = me->plugin->Desc();
        [dlg addNote:NS(FormatW(L"%s%s%s, %s, %zu parameters.", pd.name.c_str(),
                                pd.vendor.empty() ? L"" : L" by ", pd.vendor.c_str(),
                                PlugFormatName(pd.format), me->params.size()))];
    }
    else
    {
        const std::wstring who = b.plugName.empty() ? std::wstring(L"This plugin") : b.plugName;
        std::wstring where = PlugFormatFromInt(b.plugFormat) == PlugFormat::Au
            ? FormatW(L"%s is an Audio Unit that could not be loaded.", who.c_str())
            : FormatW(L"%s could not be loaded from %s.", who.c_str(), b.plugPath.c_str());
        if (!me->loadError.empty()) where += L" " + me->loadError;
        where += L" Its settings are kept, so if the plugin comes back this block will "
                 L"work again.";
        [dlg addNote:NS(where)];
    }

    me.list = [dlg addList:@"Parameters:" rows:10];
    __weak FRPluginDialog* weak = me;
    me.list.onSelect = ^(NSInteger) { [weak syncValueControls]; };

    me.slider = [dlg addSlider:@"Value:" min:0 max:kSliderRange value:0 page:kSliderRange / 20
                        format:^NSString*(int v) {
        FRPluginDialog* m = weak;
        if (!m) return @"";
        const NSInteger sel = [m selected];
        if (sel < 0) return @"";
        const PlugParam& p = m->params[(size_t)sel];
        return NS(m->plugin->ParamText(p.id, [m valueAtSlider:v param:p]));
    }];
    me.slider.onChange = ^{ [weak applyFromControls]; };

    // The popup shares the slider's row and its label, so whichever of the two
    // is showing sits in the same place, under the same words.
    NSStackView* row = (NSStackView*)me.slider.superview;
    me.choice = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    me.choice.target = me;
    me.choice.action = @selector(choiceChanged:);
    me.choice.hidden = YES;
    me.valueLabel = nil;
    if ([row isKindOfClass:[NSStackView class]])
    {
        [row insertArrangedSubview:me.choice
                           atIndex:[row.arrangedSubviews indexOfObject:me.slider] + 1];
        NSView* first = row.arrangedSubviews.firstObject;
        if ([first isKindOfClass:[NSTextField class]] && first != (NSView*)me.slider)
            me.valueLabel = (NSTextField*)first;
    }

    NSButton* editorButton = [dlg makeButton:@"Open Plugin Window…"
                                      action:^{ [weak openEditor]; }];
    NSButton* resetButton = [dlg makeButton:@"Reset to Defaults"
                                     action:^{ [weak resetToDefaults]; }];
    [dlg addRow:@[ editorButton, resetButton ]];
    NSButton* enabledBox = [dlg addCheckbox:@"Block enabled" checked:b.enabled];
    w.enabledBox = enabledBox;

    if (!me->plugin)
    {
        me.list.table.enabled = NO;
        editorButton.enabled = NO;
        resetButton.enabled = NO;
        me.slider.hidden = YES;
        me.choice.hidden = YES;
        dlg.initialFocus = enabledBox;
    }
    else
    {
        [me fillList];
        [me syncValueControls];
        editorButton.enabled = me->plugin->HasEditor();
        dlg.initialFocus = me->params.empty() ? enabledBox : me.list.table;
    }

    return ^(Block& e, std::wstring& why) {
        (void)why;
        [me readInto:e];
        e.enabled = enabledBox.state == NSControlStateValueOn;
    };
}
