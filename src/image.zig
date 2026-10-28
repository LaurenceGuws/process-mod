//! Reads one bounded PNG/JPEG as immutable workstation image bytes.
//! Presentation and provider-specific encoding remain outside this operation.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Maximum accepted image file size before allocation.
pub const max_image_bytes: usize = 8 * 1024 * 1024;

/// Bytes and metadata borrowed from the caller's request allocator.
pub const Image = struct {
    mime: []const u8,
    bytes: []const u8,
    sha256: [32]u8,
};

/// Closed image admission and filesystem failures.
pub const Error = error{
    OutOfMemory,
    InvalidPath,
    ImageNotFound,
    ImageReadFailed,
    ImageTooLarge,
    UnsupportedImage,
    InvalidImage,
};

/// Read an exact regular file without following its final symlink.
pub fn read(a: Allocator, io: Io, path: []const u8) Error!Image {
    if (!std.fs.path.isAbsolute(path) or path.len == 0 or path.len > 4096 or
        std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const mime = if (std.mem.endsWith(u8, path, ".png"))
        "image/png"
    else if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg"))
        "image/jpeg"
    else
        return error.UnsupportedImage;
    const file = Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false }) catch |failure|
        return if (failure == error.FileNotFound) error.ImageNotFound else error.ImageReadFailed;
    defer file.close(io);
    const stat = file.stat(io) catch return error.ImageReadFailed;
    if (stat.kind != .file) return error.ImageReadFailed;
    if (stat.size == 0 or stat.size > max_image_bytes) return error.ImageTooLarge;
    const bytes = a.alloc(u8, @intCast(stat.size)) catch return error.OutOfMemory;
    errdefer a.free(bytes);
    const count = file.readPositionalAll(io, bytes, 0) catch return error.ImageReadFailed;
    if (count != bytes.len) return error.ImageReadFailed;
    if (!validBytes(mime, bytes)) return error.InvalidImage;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return .{ .mime = mime, .bytes = bytes, .sha256 = digest };
}

/// Reject mismatched signatures and structurally malformed PNG chunks.
pub fn validBytes(mime: []const u8, bytes: []const u8) bool {
    if (std.mem.eql(u8, mime, "image/png")) return validPng(bytes);
    if (std.mem.eql(u8, mime, "image/jpeg")) {
        return bytes.len >= 5 and std.mem.eql(u8, bytes[0..3], "\xff\xd8\xff") and
            std.mem.eql(u8, bytes[bytes.len - 2 ..], "\xff\xd9");
    }
    return false;
}

fn validPng(bytes: []const u8) bool {
    const signature = "\x89PNG\r\n\x1a\n";
    if (bytes.len < signature.len + 12 or !std.mem.eql(u8, bytes[0..signature.len], signature)) return false;

    var offset: usize = signature.len;
    var color_type: u8 = 0xff;
    var saw_palette = false;
    var saw_image_data = false;
    var image_data_closed = false;
    while (offset < bytes.len) {
        if (bytes.len - offset < 12) return false;
        const length: usize = @intCast(std.mem.readInt(u32, bytes[offset..][0..4], .big));
        if (length > bytes.len - offset - 12) return false;
        const type_start = offset + 4;
        const data_start = offset + 8;
        const data_end = data_start + length;
        const chunk_end = data_end + 4;
        const kind = bytes[type_start..data_start];
        if (!validPngChunkType(kind)) return false;
        const expected_crc = std.mem.readInt(u32, bytes[data_end..][0..4], .big);
        if (std.hash.Crc32.hash(bytes[type_start..data_end]) != expected_crc) return false;

        if (offset == signature.len) {
            if (!std.mem.eql(u8, kind, "IHDR") or length != 13) return false;
            if (std.mem.readInt(u32, bytes[data_start..][0..4], .big) == 0 or
                std.mem.readInt(u32, bytes[data_start + 4 ..][0..4], .big) == 0) return false;
            const bit_depth = bytes[data_start + 8];
            color_type = bytes[data_start + 9];
            if (!validPngBitDepth(color_type, bit_depth)) return false;
            if (bytes[data_start + 10] != 0 or bytes[data_start + 11] != 0 or bytes[data_start + 12] > 1) return false;
        } else if (std.mem.eql(u8, kind, "IHDR")) {
            return false;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (saw_palette or saw_image_data or length == 0 or length > 768 or length % 3 != 0) return false;
            if (color_type == 0 or color_type == 4) return false;
            saw_palette = true;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            if (image_data_closed or (color_type == 3 and !saw_palette)) return false;
            saw_image_data = true;
        } else if (std.mem.eql(u8, kind, "IEND")) {
            return length == 0 and saw_image_data and chunk_end == bytes.len;
        } else {
            if ((kind[0] & 0x20) == 0) return false;
            if (saw_image_data) image_data_closed = true;
        }
        offset = chunk_end;
    }
    return false;
}

fn validPngChunkType(kind: []const u8) bool {
    if (kind.len != 4 or (kind[2] & 0x20) != 0) return false;
    for (kind) |byte| if (!std.ascii.isAlphabetic(byte)) return false;
    return true;
}

fn validPngBitDepth(color_type: u8, bit_depth: u8) bool {
    return switch (color_type) {
        0 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 or bit_depth == 16,
        2, 4, 6 => bit_depth == 8 or bit_depth == 16,
        3 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8,
        else => false,
    };
}

test "image admission rejects mismatched and truncated data" {
    try std.testing.expect(validBytes("image/jpeg", "\xff\xd8\xffimage\xff\xd9"));
    try std.testing.expect(!validBytes("image/png", "\xff\xd8\xffimage\xff\xd9"));
    try std.testing.expect(!validBytes("image/jpeg", "\xff\xd8\xffimage"));
    try std.testing.expect(!validBytes("image/png", "\x89PNG\r\n\x1a\n"));
}

fn appendPngChunk(a: Allocator, out: *std.ArrayList(u8), kind: []const u8, data: []const u8) !void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(data.len), .big);
    try out.appendSlice(a, &length);
    try out.appendSlice(a, kind);
    try out.appendSlice(a, data);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    var checksum: [4]u8 = undefined;
    std.mem.writeInt(u32, &checksum, crc.final(), .big);
    try out.appendSlice(a, &checksum);
}

test "PNG rejects CRC tampering, extra IEND bytes and unknown critical chunks" {
    const a = std.testing.allocator;
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(a);
    try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
    try appendPngChunk(a, &png, "IHDR", &.{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0 });
    try appendPngChunk(a, &png, "IDAT", "data");
    try appendPngChunk(a, &png, "IEND", "");
    try std.testing.expect(validBytes("image/png", png.items));
    png.items[20] ^= 1;
    try std.testing.expect(!validBytes("image/png", png.items));
    png.items[20] ^= 1;
    try png.append(a, 0);
    try std.testing.expect(!validBytes("image/png", png.items));
    png.items.len -= 1;
    const critical_at = png.items.len - 12;
    @memcpy(png.items[critical_at + 4 ..][0..4], "NOPE");
    try std.testing.expect(!validBytes("image/png", png.items));
}
