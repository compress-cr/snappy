# snappy

Pure-Crystal, zero-dependency implementation of Google's **Snappy** block compression and decompression format.

Uses 64 KiB fragment compression with pooled `UInt16` hash tables, 64-bit word match extension, and zero-allocation buffer-to-buffer APIs suitable for high-throughput storage engines and columnar formats (Parquet, ORC, Avro).

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  snappy:
    github: compress-cr/snappy
```

Requires Crystal `>= 1.22.0` and has zero third-party dependencies.

## Usage

```crystal
require "snappy"

data = ("hello snappy world! " * 100).to_slice

# Allocating convenience API
compressed = Snappy.compress(data)
uncompressed_len = Snappy.uncompressed_length(compressed)
restored = Snappy.decompress(compressed)

# Zero-allocation buffer API
comp_buf = Bytes.new(Snappy.max_compressed_length(data.size))
comp_len = Snappy.compress_into(data, comp_buf)

out_buf = Bytes.new(uncompressed_len)
out_len = Snappy.decompress_into(comp_buf[0, comp_len], out_buf)
```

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
