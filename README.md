# snappy

Pure-Crystal, zero-dependency implementation of Google's **Snappy** block compression and decompression format.

Uses 64 KiB fragment compression with pooled `UInt16` hash tables, 64-bit word match extension, and zero-allocation buffer and raw-pointer APIs suitable for high-throughput storage engines and columnar formats (Parquet, ORC, Avro).

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  snappy:
    github: compress-cr/snappy
```

Requires Crystal `>= 1.22.0` and has zero third-party dependencies.

## Usage

### Allocating Convenience API

```crystal
require "snappy"

data = ("hello snappy world! " * 100).to_slice

compressed = Snappy.compress(data)
uncompressed_len = Snappy.uncompressed_length(compressed) # => 2000
restored = Snappy.decompress(compressed)
```

> **Memory note:** `Snappy.compress` allocates a buffer of size `Snappy.max_compressed_length(input.size)` and returns a zero-copy subslice `dst[0, written]`. If you retain compressed slices long-term and want to release excess capacity, call `.dup` or use `Snappy.compress_into` with a reusable scratch buffer.

### Zero-Allocation Buffer API & Caller-Owned Hash Table

Pass pre-allocated destination buffers to `compress_into` and `decompress_into` to avoid per-call allocations. In tight loops, you can also pass a reusable `hash_table` (`Slice(UInt16)` of at least `Snappy::HASH_SIZE` elements) to `compress_into` to avoid internal hash-table pool synchronization overhead:

```crystal
require "snappy"

data = ("hello snappy world! " * 100).to_slice

comp_buf = Bytes.new(Snappy.max_compressed_length(data.size))
hash_table = Slice(UInt16).new(Snappy::HASH_SIZE, 0_u16)
comp_len = Snappy.compress_into(data, comp_buf, hash_table)

compressed = comp_buf[0, comp_len]
out_buf = Bytes.new(Snappy.uncompressed_length(compressed))
out_len = Snappy.decompress_into(compressed, out_buf)
```

### Raw-Pointer Overloads

For FFI, custom allocators, or mmap-backed storage engines, raw `Pointer(UInt8)` overloads are available on `uncompressed_length`, `compress_into`, and `decompress_into`:

```crystal
require "snappy"

data = ("raw pointer snappy! " * 50).to_slice
comp_buf = Bytes.new(Snappy.max_compressed_length(data.size))
hash_table = Slice(UInt16).new(Snappy::HASH_SIZE, 0_u16)

# Compress directly into a destination pointer (caller guarantees capacity >= max_compressed_length)
comp_len = Snappy.compress_into(data, comp_buf.to_unsafe, hash_table)

# Read uncompressed length and header varint size from a raw pointer
ulen, header_bytes = Snappy.uncompressed_length(comp_buf.to_unsafe, comp_len)

# Decompress directly into a destination pointer with explicit capacity
out_buf = Bytes.new(ulen)
out_len = Snappy.decompress_into(comp_buf[0, comp_len], out_buf.to_unsafe, out_buf.size)
```

### Error Handling

All format errors (truncated input, invalid copy offsets, size mismatches, varint overflows) and undersized destination buffers raise `Snappy::Error`. Negative length arguments passed to `max_compressed_length` raise `ArgumentError`.

## Development

```bash
crystal tool format --check src spec bench
crystal spec
crystal spec -Dexecution_context
crystal build --release --no-debug -Dexecution_context bench/benchmark.cr -o /tmp/snappy-bench
/tmp/snappy-bench --quick
/tmp/snappy-bench --quick --json
```

## License

MIT — see [LICENSE](LICENSE).
