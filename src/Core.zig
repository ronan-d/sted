const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Init = std.process.Init;

const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const Callback = @import("Callback.zig");
const commands = @import("commands.zig");
const highlight = @import("highlight.zig");
const Highlighter = highlight.Highlighter;
const key_registry = @import("key_registry.zig");
const GlobalCommand = key_registry.GlobalCommand;
const render = @import("render.zig");
const shortcuts = @import("shortcuts.zig");
const Srcprg = @import("srcprg.zig").Srcprg;
const ui_layout = @import("ui_layout.zig");

global_commands: commands.Map(GlobalCommand),
highlighter: Highlighter,
init: Init,
k_reg: key_registry.Registry,
mode_state: modes.ModeState,
shortcut_pane: shortcuts.Pane,
srcprg: Srcprg,
text_view: *gtk.TextView,

const Self = @This();

pub fn new(init: Init, text_view: *gtk.TextView) !Self {
    const registry = try key_registry.Registry.init(init.gpa);

    return Self{
        .global_commands = undefined,
        .highlighter = highlight.init(text_view.getBuffer()),
        .init = init,
        .k_reg = registry,
        .mode_state = .normal,
        .shortcut_pane = try shortcuts.Pane.init(init.gpa),
        .srcprg = try Srcprg.new(
            init.io,
            init.gpa,
        ),
        .text_view = text_view,
    };
}

pub fn deinit(self: *Self) void {
    self.srcprg.deinit(self.init.io, self.init.gpa);
}

pub fn refresh(self: *Self) Allocator.Error!void {
    const c = self.srcprg.cursor;

    const m = c.getMask();

    for (commands.all_commands) |cmd| {
        self.global_commands.getPtr(cmd).enabled = m.get(cmd);
    }

    {
        var it = self.k_reg.local_map.valueIterator();
        while (it.next()) |local_cmd| {
            self.shortcut_pane.vbox.remove(local_cmd.pane_row.as(gtk.Widget));
        }
    }

    self.k_reg.local_map.clearRetainingCapacity();

    for (c.cmds) |*cmd| {
        try self.bindLocal(cmd);
    }

    self.shortcut_pane.update(m);

    try render.renderNormal(
        self.text_view.getBuffer(),
        self.highlighter,
        self.srcprg.tree,
        self.srcprg.cursor.cursor_pos,
        self.init.gpa,
    );
}

const LocalCommand = struct {
    callback: Callback,
    pane_row: *gtk.Box,
};

const LocalMap = std.AutoHashMap(key_registry.xkb.xkb_keycode_t, LocalCommand);

fn instructionCallback(instruction: *const commands.Command) Callback {
    const local_module = struct {
        fn cb(c: *Self, cmd: *const commands.Command) !void {
            try c.srcprg.cursor.perform(c.init.io, cmd.*);
            try c.refresh();
        }

        fn wrapper(c: *Self, cmd: *const commands.Command) void {
            cb(c, cmd) catch unreachable;
        }
    };

    return Callback.init(*const commands.Command, local_module.wrapper, instruction);
}

pub fn bindCommandToCallback(core: *Self, command: commands.Command, key: key_registry.Key, callback: Callback) !void {
    const global_command = core.global_commands.getPtr(command);

    global_command.* = GlobalCommand{
        .callback = callback,
        .enabled = undefined,
    };

    try core.k_reg.acquireSpecific(key, global_command);
}

pub fn bindInstruction(core: *Self, instruction: *const commands.Command, key: key_registry.Key) !void {
    try core.bindCommandToCallback(instruction.*, key, instructionCallback(instruction));
}

fn bindLocal(core: *Self, command: *const commands.DynamicCommand) !void {
    const local_module = struct {
        fn cb(c: *Self, cmd: *const commands.DynamicCommand) void {
            c.executeCommand(cmd.*) catch unreachable;
        }
    };

    const callback = Callback.init(*const commands.DynamicCommand, local_module.cb, command);

    const k = core.k_reg.bestKeyAvailable() orelse unreachable;

    const pane_row = try shortcuts.makeRow(command.display_text, k, core.init.gpa);

    core.shortcut_pane.vbox.append(pane_row.as(gtk.Widget));

    const local_cmd = key_registry.LocalCommand{
        .callback = callback,
        .pane_row = pane_row,
    };

    try core.k_reg.local_map.put(k.xkbKeycode(), local_cmd);
}

fn refreshCb(device: *gdk.Device, _: *gobject.ParamSpec, core: *Self) callconv(.c) void {
    core.refreshLabels(device.getDisplay());
}

pub fn registerKeymapChangeCallbacks(core: *Self) void {
    const display = gdk.Display.getDefault() orelse unreachable;

    const seat = display.getDefaultSeat() orelse unreachable;

    const keyboard = seat.getKeyboard() orelse unreachable;

    _ = gobject.Object.signals.notify.connect(
        keyboard,
        *Self,
        refreshCb,
        core,
        .{ .detail = "active-layout-index" },
    );

    _ = gobject.Object.signals.notify.connect(
        keyboard,
        *Self,
        refreshCb,
        core,
        .{ .detail = "layout-names" },
    );
}

fn setRowText(row: *gtk.Box, k: key_registry.Key, display: *gdk.Display) void {
    const text = k.getLabel(display);
    defer glib.free(text);

    const label_widget = row.as(gtk.Widget).getFirstChild() orelse unreachable;

    const label = gobject.ext.cast(gtk.Label, label_widget) orelse unreachable;

    label.setText(text);
}

fn refreshLabels(self: *Self, display: *gdk.Display) void {
    for (commands.all_commands) |cmd| {
        const k = key_registry.keyForCommand(cmd);

        setRowText(self.shortcut_pane.global_rows.get(cmd), k, display);
    }

    {
        var it = self.k_reg.local_map.iterator();
        while (it.next()) |entry| {
            const k = key_registry.Key.fromXkbKeycode(entry.key_ptr.*);

            setRowText(entry.value_ptr.pane_row, k, display);
        }
    }
}

pub const modes = struct {
    pub const Mode = enum {
        normal,
        text_input,
    };

    const ModeState = union(Mode) {
        normal,
        // In text input mode, we store the function we'll call when the
        // identifier is completed.
        text_input: struct {
            f: IdFunc,
            editable_region: EditableRegion,
            handler_id: c_ulong,
        },
    };
};

fn onInsertText(
    text_buffer: *gtk.TextBuffer,
    iter: *gtk.TextIter,
    p_text: [*:0]u8,
    p_len: c_int,
    core: *Self,
) callconv(.c) void {
    for (0..@intCast(p_len)) |i| {
        const mark = switch (core.mode_state) {
            .normal => unreachable,
            .text_input => |x| x.editable_region.start,
        };

        var first_iter: gtk.TextIter = undefined;
        text_buffer.getIterAtMark(&first_iter, mark);

        const character_is_ok = (if (iter.equal(&first_iter) != 0)
            &std.ascii.isAlphabetic
        else
            &std.ascii.isAlphanumeric)(p_text[i]);

        if (!character_is_ok) {
            gobject.signalStopEmissionByName(text_buffer.as(gobject.Object), "insert-text");
            return;
        }
    }
}

pub fn switchToTextInputMode(self: *Self, f: IdFunc) !void {
    self.text_view.setEditable(1);
    self.text_view.setCursorVisible(1);

    const editable_region = try render.renderTextInput(
        self.text_view.getBuffer(),
        self.highlighter,
        self.srcprg.tree,
        self.srcprg.cursor.cursor_pos,
        self.init.gpa,
    );

    const buf = self.text_view.getBuffer();

    const handler_id = gtk.TextBuffer.signals.insert_text.connect(buf, *Self, onInsertText, self, .{});
    self.mode_state = .{ .text_input = .{
        .f = f,
        .editable_region = editable_region,
        .handler_id = handler_id,
    } };

    var cursor: gtk.TextIter = undefined;
    buf.getIterAtMark(&cursor, editable_region.start);

    buf.placeCursor(&cursor);
}

pub fn switchToNormalMode(self: *Self, f: IdFunc, editable_region: EditableRegion) Error!void {
    self.text_view.setEditable(0);
    self.text_view.setCursorVisible(0);

    // The text the user inserted is between the input_start and input_end text
    // marks.

    {
        const buf = self.text_view.getBuffer();

        const text = editable_region.getText(buf);
        defer glib.free(text);

        const id = Identifier{ .text = std.mem.span(text) };

        try f(self.srcprg.cursor.cursor_pos.ptr, id, self.init.gpa);

        editable_region.deinit(buf);
    }

    self.mode_state = .normal;
}

// The text is supposed to follow the "usual" constraints on identifiers in
// programming languages. As in Unicode TR31 for example.
pub const Identifier = struct {
    text: []u8,
};

pub fn executeCommand(self: *Self, command: commands.DynamicCommand) !void {
    switch (command.func) {
        .parameterless => |f| {
            try f(self.srcprg.cursor.cursor_pos.ptr, self.init.gpa);
            try self.refresh();
        },
        .from_identifier => |f| {
            try self.switchToTextInputMode(f);
        },
    }
}

pub const IdFunc = *const fn (*anyopaque, id: Identifier, gpa: Allocator) Error!void;

pub const EditableRegion = struct {
    start: *gtk.TextMark,
    end: *gtk.TextMark,

    fn getText(self: EditableRegion, buf: *gtk.TextBuffer) [*:0]u8 {
        var s: gtk.TextIter = undefined;
        buf.getIterAtMark(&s, self.start);

        var e: gtk.TextIter = undefined;
        buf.getIterAtMark(&e, self.end);

        return buf.getText(&s, &e, 1);
    }

    fn print(self: EditableRegion, buf: *gtk.TextBuffer) void {
        const text = self.getText(buf);
        defer glib.free(text);
        std.debug.print("{s}\n", .{text});
    }

    fn deinit(self: EditableRegion, buf: *gtk.TextBuffer) void {
        buf.deleteMark(self.start);
        buf.deleteMark(self.end);
    }
};
