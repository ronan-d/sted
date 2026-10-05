const std = @import("std");
const Allocator = std.mem.Allocator;

const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const pango = @import("pango");

const Callback = @import("Callback.zig");
const commands = @import("commands.zig");
const Core = @import("Core.zig");
const Frame = @import("Frame.zig");
const key_registry = @import("key_registry.zig");
const shortcuts = @import("shortcuts.zig");
const Srcprg = @import("srcprg.zig").Srcprg;
const StedApp = @import("stedapp.zig").StedApp;
const ThreadCursor = @import("ThreadCursor.zig");
const instruction = ThreadCursor.instruction;
const Tree = @import("Tree.zig");
const ui_layout = @import("ui_layout.zig");

pub const StedWindow = extern struct {
    parent_instance: Parent,
    core: *Core,

    pub const Parent = adw.ApplicationWindow;

    pub fn as(app: *StedWindow, comptime T: type) *T {
        return gobject.ext.as(T, app);
    }

    pub const getGObjectType = gobject.ext.defineClass(StedWindow, .{
        .classInit = Class.init,
        .parent_class = &Class.parent,
    });

    fn finalizeImpl(win: *StedWindow) callconv(.c) void {
        win.deinit();

        gobject.Object.virtual_methods.finalize.call(Class.parent, win.as(Parent));
    }

    pub const Class = extern struct {
        parent_class: Parent.Class,

        var parent: *Parent.Class = undefined;

        pub const Instance = StedWindow;

        fn init(class: *Class) callconv(.c) void {
            gobject.Object.virtual_methods.finalize.implement(class, &finalizeImpl);
        }
    };

    pub fn new(app: *StedApp) !*StedWindow {
        const win = gobject.ext.newInstance(StedWindow, .{
            .application = app,
        });

        win.as(gtk.Window).setTitle("Sted");

        const text_view = gtk.TextView.new();
        text_view.setEditable(0);
        text_view.setCursorVisible(0);
        text_view.setMonospace(1);

        win.core = try app.init.gpa.create(Core);
        win.core.* = try Core.new(app.init.*, text_view);

        text_view.as(gtk.Widget).setSizeRequest(
            4 * ui_layout.unit_in_pixels,
            4 * ui_layout.unit_in_pixels,
        );

        const paned = gtk.Paned.new(gtk.Orientation.horizontal);
        paned.setStartChild(text_view.as(gtk.Widget));

        paned.setEndChild(win.core.shortcut_pane.vbox.as(gtk.Widget));

        paned.setResizeStartChild(1);
        paned.setResizeEndChild(0);
        paned.setShrinkStartChild(0);
        paned.setShrinkEndChild(0);

        const toolbar_view = adw.ToolbarView.new();

        toolbar_view.addTopBar(adw.HeaderBar.new().as(gtk.Widget));

        toolbar_view.setContent(paned.as(gtk.Widget));

        win.as(adw.ApplicationWindow).setContent(toolbar_view.as(gtk.Widget));

        win.core.registerKeymapChangeCallbacks();

        key_registry.setUpController(win.core, win.as(gtk.Widget));

        for (commands.all_commands) |*c| {
            const k = key_registry.keyForCommand(c.*);
            try win.core.bindInstruction(c, k);
        }

        try win.core.refresh();

        return win;
    }

    const Self = @This();

    pub fn deinit(_: *Self) void {}
};
