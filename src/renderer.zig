//! Renders pages in a background thread. The thread opens its own copy of each
//! document, because a poppler document is not safe to use from two threads.

const std = @import("std");
const c = @import("c");
const docmod = @import("document.zig");
const Document = docmod.Document;

/// Tells versions of a file apart without reading it.
pub const FileId = struct {
    device: u32,
    inode: u64,
    size: u64,
    mtime: u64,
    mtime_ns: u32,

    pub fn of(path: [*:0]const u8) ?FileId {
        const file = c.g_file_new_for_commandline_arg(path);
        defer c.g_object_unref(file);
        const info = c.g_file_query_info(file, "unix::device,unix::inode,standard::size,time::modified,time::modified-nsec", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return null;
        defer c.g_object_unref(info);
        return .{
            .device = c.g_file_info_get_attribute_uint32(info, "unix::device"),
            .inode = c.g_file_info_get_attribute_uint64(info, "unix::inode"),
            .size = c.g_file_info_get_attribute_uint64(info, "standard::size"),
            .mtime = c.g_file_info_get_attribute_uint64(info, "time::modified"),
            .mtime_ns = c.g_file_info_get_attribute_uint32(info, "time::modified-nsec"),
        };
    }
};

/// The thread's copy of a document. Only the thread uses `doc`.
pub const Copy = struct {
    gpa: std.mem.Allocator,
    pool: *c.GThreadPool,
    /// Never used again, unlike the address of a freed copy.
    serial: u64,
    path: [:0]u8,
    password: ?[:0]u8,
    /// The version of the file that the copy must be of.
    file: FileId,
    /// Opened for the first page.
    doc: ?Document = null,
    close: Task,

    /// Frees the copy once the thread is done with it.
    pub fn release(self: *Copy) void {
        _ = c.g_thread_pool_push(self.pool, &self.close, null);
    }

    fn destroy(self: *Copy) void {
        if (self.doc) |*d| d.deinit();
        self.gpa.free(self.path);
        docmod.freePassword(self.gpa, self.password);
        self.gpa.destroy(self);
    }

    fn render(self: *Copy, page: usize, scale: f64) ?*c.cairo_surface_t {
        if (self.doc == null) {
            var err: [512]u8 = undefined;
            var doc = Document.open(self.gpa, self.path, self.password, &err) catch return null;
            // Checked after opening, so that a file replaced before is noticed.
            if (!std.meta.eql(FileId.of(self.path), self.file)) {
                doc.deinit();
                return null;
            }
            self.doc = doc;
        }
        return self.doc.?.render(page, scale, false);
    }
};

pub const Job = struct {
    copy: *Copy,
    /// Of `copy`, which may be gone when the job is done.
    serial: u64,
    page: usize,
    scale: f64,
    thumb: bool,
    /// The result; null when the copy cannot render the page.
    surface: ?*c.cairo_surface_t = null,
};

const Task = union(enum) { render: Job, close: *Copy };

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    pool: *c.GThreadPool,
    /// Called in the main loop when a job is done; it must call `take`.
    done: c.GSourceFunc,
    data: c.gpointer,
    /// One job at a time: what to render next is decided when it is done.
    task: Task = undefined,
    busy: bool = false,
    serial: u64 = 0,

    pub fn create(gpa: std.mem.Allocator, done: c.GSourceFunc, data: c.gpointer) !*Renderer {
        const self = try gpa.create(Renderer);
        errdefer gpa.destroy(self);
        const pool = c.g_thread_pool_new(&run, self, 1, 0, null) orelse return error.OutOfMemory;
        self.* = .{ .gpa = gpa, .pool = pool, .done = done, .data = data };
        return self;
    }

    /// Waits for the job in progress. All copies must have been released.
    pub fn destroy(self: *Renderer) void {
        c.g_thread_pool_free(self.pool, 0, 1);
        if (self.busy) if (self.take().surface) |s| c.cairo_surface_destroy(s);
        self.gpa.destroy(self);
    }

    /// A copy of `doc`, which was opened from the version `file`.
    pub fn copyOf(self: *Renderer, doc: *const Document, file: FileId) !*Copy {
        const copy = try self.gpa.create(Copy);
        errdefer self.gpa.destroy(copy);
        const path = try self.gpa.dupeSentinel(u8, doc.path, 0);
        errdefer self.gpa.free(path);
        const password = if (doc.password) |p| try self.gpa.dupeSentinel(u8, p, 0) else null;
        self.serial += 1;
        copy.* = .{ .gpa = self.gpa, .pool = self.pool, .serial = self.serial, .path = path, .password = password, .file = file, .close = .{ .close = copy } };
        return copy;
    }

    /// Starts a job. Call only when not `busy`.
    pub fn start(self: *Renderer, copy: *Copy, page: usize, scale: f64, thumb: bool) void {
        self.busy = true;
        self.task = .{ .render = .{ .copy = copy, .serial = copy.serial, .page = page, .scale = scale, .thumb = thumb } };
        _ = c.g_thread_pool_push(self.pool, &self.task, null);
    }

    /// The finished job. The caller owns its surface.
    pub fn take(self: *Renderer) Job {
        self.busy = false;
        return self.task.render;
    }

    fn run(data: c.gpointer, user: c.gpointer) callconv(.c) void {
        const task: *Task = @ptrCast(@alignCast(data));
        const self: *Renderer = @ptrCast(@alignCast(user));
        switch (task.*) {
            .close => |copy| copy.destroy(),
            .render => |*job| {
                job.surface = job.copy.render(job.page, job.scale);
                // Before the next redraw, whose priority is a little lower.
                _ = c.g_idle_add_full(c.G_PRIORITY_HIGH_IDLE, self.done, self.data, null);
            },
        }
    }
};
