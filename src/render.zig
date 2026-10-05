const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

const gtk = @import("gtk");

const Core = @import("Core.zig");
const highlight = @import("highlight.zig");
const Highlighter = highlight.Highlighter;
const Tag = highlight.Tag;
const Tree = @import("Tree.zig");

pub const Sink = struct {
    buf: *gtk.TextBuffer,
    cursor: *anyopaque,
    indentation_level: usize,
    highlighter: Highlighter,
    active_tag: ?Tag,
    skip: bool,
    mode: Mode,
    cursor_start: ?*gtk.TextMark,

    const indentation_unit = 2;

    const Self = @This();

    pub fn init(buf: *gtk.TextBuffer, highlighter: Highlighter, cursor: *anyopaque, mode: Mode) Self {
        buf.setText("", 0);

        return Self{
            .buf = buf,
            .cursor = cursor,
            .indentation_level = 0,
            .highlighter = highlighter,
            .active_tag = null,
            .skip = false,
            .mode = mode,
            .cursor_start = null,
        };
    }

    pub fn startNode(self: *Self, node: *anyopaque) void {
        if (self.cursor == node) {
            var end: gtk.TextIter = undefined;
            self.buf.getEndIter(&end);

            std.debug.assert(self.cursor_start == null);

            self.cursor_start = self.buf.createMark("cursor-start", &end, 1);
            switch (self.mode) {
                .normal => {},
                .text_input => {
                    self.skip = true;
                },
            }
        }
    }

    pub fn endNode(self: *Self, node: *anyopaque) void {
        if (self.cursor == node) {
            switch (self.mode) {
                .normal => {
                    var start: gtk.TextIter = undefined;
                    self.buf.getIterAtMark(&start, self.cursor_start.?);

                    var end: gtk.TextIter = undefined;
                    self.buf.getEndIter(&end);

                    self.buf.applyTag(self.highlighter.get(.cursor), &start, &end);
                },
                .text_input => {
                    self.skip = false;
                },
            }
        }
    }

    pub fn append(self: *Self, s: []const u8) Error!void {
        self.innerAppend(s, null);
    }

    pub fn increaseIndentation(self: *Self) void {
        self.indentation_level += 1;
    }

    pub fn decreaseIndentation(self: *Self) void {
        self.indentation_level -= 1;
    }

    pub fn breakLine(self: *Self) !void {
        const n = self.indentation_level * indentation_unit;

        try self.append("\n");

        for (0..n) |_| {
            try self.append(" ");
        }
    }

    pub fn appendHole(self: *Self) !void {
        try self.append("◆");
    }

    pub fn tagged(self: *Self, s: []const u8, tag: Tag) void {
        self.innerAppend(s, tag);
    }

    fn innerAppend(self: *Self, s: []const u8, tag: ?Tag) void {
        if (self.skip) {
            return;
        } else {}

        const last_arg: ?*anyopaque = null;

        var end: gtk.TextIter = undefined;
        self.buf.getEndIter(&end);

        const merged_tag = tag orelse self.active_tag;

        if (merged_tag) |t| {
            self.buf.insertWithTags(
                &end,
                @ptrCast(s.ptr),
                @intCast(s.len),
                self.highlighter.get(t),
                last_arg,
            );
        } else {
            self.buf.insert(&end, @ptrCast(s.ptr), @intCast(s.len));
        }
    }

    pub fn deinit(self: *Self) void {
        switch (self.mode) {
            .normal => if (self.cursor_start) |p| {
                self.buf.deleteMark(p);
            },
            .text_input => {},
        }
    }
};

const Mode = Core.modes.Mode;

pub fn renderNormal(
    buf: *gtk.TextBuffer,
    highlighter: Highlighter,
    root: Tree,
    cursor_pos: Tree,
    gpa: Allocator,
) !void {
    var sink = Sink.init(buf, highlighter, cursor_pos.ptr, .normal);
    defer sink.deinit();

    try root.render(gpa, &sink);
}

pub fn renderTextInput(
    buf: *gtk.TextBuffer,
    highlighter: Highlighter,
    root: Tree,
    cursor_pos: Tree,
    gpa: Allocator,
) !Core.EditableRegion {
    var sink = Sink.init(buf, highlighter, cursor_pos.ptr, .text_input);
    defer sink.deinit();

    try root.render(gpa, &sink);

    return switch (sink.mode) {
        .normal => unreachable,
        .text_input => blk: {
            const mark = sink.cursor_start.?;

            var it: gtk.TextIter = undefined;
            buf.getIterAtMark(&it, mark);

            const end_mark = buf.createMark("input-end", &it, 0);

            break :blk .{ .start = mark, .end = end_mark };
        },
    };
}
