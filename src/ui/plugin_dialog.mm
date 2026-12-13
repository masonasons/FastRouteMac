#include "app.h"
#include "controls.h"
#include "plugins/plugins.h"

#include <algorithm>
#include <memory>

// ---------------------------------------------------------------------------
// A plugin block's parameters, and the plugin's own editor
//
// The parameter list is the point of this dialog. A plugin's own window is a
// picture of knobs: usable if you can see it, and nothing at all if you cannot.
// So every parameter the plugin declares is listed as text, with its value
// spelled the way the plugin spells it, and edited with a slider or a popup
// like any other setting in FastRoute. The editor is a button under it, for
// the parts of a plugin its parameter list does not describe.
//
// The dialog loads its own copy of the plugin rather than reaching into the
// one the audio graph is running. That means changes are heard when OK or
// Apply is pressed rather than while the slider moves - the same as every
// other block dialog here - and it keeps the audio thread out of a dialog's
// lifetime.
//
// The dialog is app-modal, and a modal session shuts every other window out
// of events. The editor window says it works while modal, which is what lets
// somebody use the plugin's own knobs with the dialog still up.
// ---------------------------------------------------------------------------

namespace {

const int kSliderRange = 1000;

}   // namespace

// The window the plugin's editor sits in. Escape closes it, wherever the
// focus is inside the plugin's view: plugin views swallow keys, so Escape is
// caught before the view sees it.
@interface FRPluginEditorWindow : NSWindow
@property (nonatomic, copy) void (^onClose)(void);
@end

@implementation FRPluginEditorWindow
- (BOOL)worksWhenModal { return YES; }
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

// Everything the dialog keeps between events: the block being edited (a copy,
// written back on OK), the dialog's own instance of the plugin, and the
// controls that change with the selected parameter.
@interface FRPluginDialog : NSObject <NSWindowDelegate>
{
@public
    Block work;
    std::unique_ptr<PluginInstance> plugin;
    std::vector<PlugParam> params;
    std::wstring loadError;
}
@property (nonatomic, strong) FRDialog* dialog;
@property (nonatomic, strong) FRList* list;
@property (nonatomic, strong) FRSlider* slider;
@property (nonatomic, strong) NSPopUpButton* choice;
@property (nonatomic, strong) NSTextField* valueLabel;
@property (nonatomic, strong) NSButton* editorButton;
@property (nonatomic, strong) NSButton* resetButton;
@property (nonatomic, strong) NSButton* enabledBox;
@property (nonatomic, strong) FRPluginEditorWindow* editor;
// Set while the controls are being filled from the plugin, so that putting a
// value into the slider is not mistaken for the user moving it.
@property (nonatomic) BOOL syncing;
@end

@implementation FRPluginDialog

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
    [self.slider setReadoutText:NS(plugin->ParamText(p.id, v))];
    [self.list setText:[self rowText:(size_t)sel] row:sel];
}

- (void)choiceChanged:(id)sender
{
    (void)sender;
    [self applyFromControls];
}

- (void)resetToDefaults
{
    if (!plugin) return;
    for (const PlugParam& p : params) plugin->SetParam(p.id, p.defaultValue);
    [self fillList];
    [self syncValueControls];
    [self.dialog.window makeFirstResponder:self.list.table];
}

// Reads every parameter out of the plugin and into the block. This is what
// makes an edit stick, and it is also how the plugin's own editor is read
// back: whatever it changed is simply what the plugin now says it is set to.
- (void)harvest
{
    if (!plugin) return;
    work.plugParams.clear();
    for (const PlugParam& p : params) work.plugParams.push_back({ p.id, plugin->GetParam(p.id) });
}

// --- the editor window -----------------------------------------------------

- (void)openEditor
{
    if (!plugin) return;
    if (self.editor) { [self.editor makeKeyAndOrderFront:nil]; return; }
    if (!plugin->HasEditor())
    {
        ShowAlert(self.dialog.window, @"This plugin has no editor of its own. Its "
                                      @"parameters are all in the list.", NO);
        return;
    }

    FRPluginEditorWindow* win = [[FRPluginEditorWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 640, 400)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    win.releasedWhenClosed = NO;
    win.title = NS(work.plugName + L" - FastRoute");
    win.delegate = self;
    // The plugin's view is attached to a plain view of our own, so that the
    // window's content view stays ours to size.
    NSView* host = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 400)];
    win.contentView = host;

    int w = 640, h = 400;
    std::wstring err;
    if (!plugin->OpenEditor((__bridge WindowHandle)host, &w, &h, &err))
    {
        ShowAlert(self.dialog.window,
                  NS(err.empty() ? std::wstring(L"The plugin's editor would not open.") : err), YES);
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
}

// Closes the editor window, telling the plugin to let go first, and reads the
// parameters back so the list shows what the editor did.
- (void)closeEditor
{
    if (!self.editor) return;
    FRPluginEditorWindow* win = self.editor;
    self.editor = nil;
    win.delegate = nil;
    if (plugin) plugin->CloseEditor();
    [win orderOut:nil];
    [win close];
    [self fillList];
    [self syncValueControls];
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

bool EditPluginBlock(NSWindow* parent, Block& b, BlockApplyFn apply)
{
    FRPluginDialog* ctx = [FRPluginDialog new];
    ctx->work = b;

    PluginDesc d;
    d.format = PlugFormatFromInt(b.plugFormat);
    d.path = b.plugPath;
    d.uid = b.plugUid;
    d.name = b.plugName;

    std::wstring err;
    ctx->plugin = LoadPlugin(d, &err);
    if (ctx->plugin)
    {
        // A plugin has to be running before it will answer about its
        // parameters in any useful way, so it is started here at the rate the
        // session would use. Nothing is fed through it.
        std::wstring startErr;
        if (!ctx->plugin->Start(kDefaultRate, kMaxRenderBlock, &startErr))
            LogError(FormatW(L"%s would not start for its settings dialog. %s",
                             d.name.c_str(), startErr.c_str()));
        ctx->params = ctx->plugin->Params();
        // Whatever the block last had is put back before anything is shown, so
        // the list reads as the settings rather than as the defaults.
        for (const auto& kv : b.plugParams) ctx->plugin->SetParam(kv.first, kv.second);
    }
    else
    {
        ctx->loadError = err;
        if (!err.empty()) LogError(err);
    }

    FRDialog* dlg = [[FRDialog alloc] initWithTitle:@"Plugin Block"];
    ctx.dialog = dlg;
    dlg.hasApply = YES;

    // What this is, or why it is not there.
    if (ctx->plugin)
    {
        const PluginDesc& pd = ctx->plugin->Desc();
        [dlg addNote:NS(FormatW(L"%s%s%s, %s, %zu parameters.", pd.name.c_str(),
                                pd.vendor.empty() ? L"" : L" by ", pd.vendor.c_str(),
                                PlugFormatName(pd.format), ctx->params.size()))];
    }
    else
    {
        const std::wstring who = b.plugName.empty() ? std::wstring(L"This plugin") : b.plugName;
        std::wstring where = d.format == PlugFormat::Au
            ? FormatW(L"%s is an Audio Unit that could not be loaded.", who.c_str())
            : FormatW(L"%s could not be loaded from %s.", who.c_str(), b.plugPath.c_str());
        if (!ctx->loadError.empty()) where += L" " + ctx->loadError;
        where += L" Its settings are kept, so if the plugin comes back this block will "
                 L"work again.";
        [dlg addNote:NS(where)];
    }

    ctx.list = [dlg addList:@"Parameters:" rows:10];
    __weak FRPluginDialog* weak = ctx;
    ctx.list.onSelect = ^(NSInteger) { [weak syncValueControls]; };

    ctx.slider = [dlg addSlider:@"Value:" min:0 max:kSliderRange value:0 page:kSliderRange / 20
                         format:^NSString*(int v) {
        FRPluginDialog* me = weak;
        if (!me) return @"";
        const NSInteger sel = [me selected];
        if (sel < 0) return @"";
        const PlugParam& p = me->params[(size_t)sel];
        return NS(me->plugin->ParamText(p.id, [me valueAtSlider:v param:p]));
    }];
    ctx.slider.onChange = ^{ [weak applyFromControls]; };

    // The popup shares the slider's row and its label, so whichever of the two
    // is showing sits in the same place, under the same words.
    NSStackView* row = (NSStackView*)ctx.slider.superview;
    ctx.choice = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    ctx.choice.target = ctx;
    ctx.choice.action = @selector(choiceChanged:);
    ctx.choice.hidden = YES;
    if ([row isKindOfClass:[NSStackView class]])
    {
        [row insertArrangedSubview:ctx.choice atIndex:[row.arrangedSubviews indexOfObject:ctx.slider] + 1];
        NSView* first = row.arrangedSubviews.firstObject;
        if ([first isKindOfClass:[NSTextField class]] && first != (NSView*)ctx.slider)
            ctx.valueLabel = (NSTextField*)first;
    }

    ctx.editorButton = [dlg makeButton:@"Open Plugin Window…" action:^{ [weak openEditor]; }];
    ctx.resetButton = [dlg makeButton:@"Reset to Defaults" action:^{ [weak resetToDefaults]; }];
    [dlg addRow:@[ ctx.editorButton, ctx.resetButton ]];
    ctx.enabledBox = [dlg addCheckbox:@"Block enabled" checked:b.enabled];

    if (!ctx->plugin)
    {
        ctx.list.table.enabled = NO;
        ctx.editorButton.enabled = NO;
        ctx.resetButton.enabled = NO;
        ctx.slider.hidden = YES;
        ctx.choice.hidden = YES;
    }
    else
    {
        [ctx fillList];
        [ctx syncValueControls];
        ctx.editorButton.enabled = ctx->plugin->HasEditor();
        dlg.initialFocus = ctx->params.empty() ? nil : ctx.list.table;
    }

    dlg.onCommit = ^BOOL(BOOL isApply) {
        FRPluginDialog* me = weak;
        if (!me) return YES;
        // The plugin's own editor may have changed things this dialog never
        // saw, so everything is read back rather than only what was touched
        // here. Apply leaves that editor open: the whole point of applying is
        // to keep working, and taking the plugin's own window away mid-edit
        // would be the opposite of that. OK closes it, and reads it back
        // first.
        if (!isApply) [me closeEditor];
        [me harvest];
        me->work.enabled = me.enabledBox.state == NSControlStateValueOn;
        if (isApply)
        {
            if (apply && !apply(me->work)) return NO;
            ApplyBeep();
        }
        return YES;
    };
    dlg.onCancel = ^{ [weak closeEditor]; };

    const BOOL ok = [dlg runModal:parent];
    [ctx closeEditor];
    if (ok) b = ctx->work;
    if (ctx->plugin) ctx->plugin->Stop();
    ctx->plugin.reset();
    return ok;
}
