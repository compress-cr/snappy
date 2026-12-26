require "sync"

# Pure-Crystal implementation of Google's Snappy block compression format.
#
# Uses 64 KiB fragment compression with pooled `UInt16` hash tables, 64-bit
# word match extension, and zero-allocation `compress_into` / `decompress_into`
# entry points (both `Bytes` and raw `Pointer(UInt8)` overloads).
#
# ```
# require "snappy"
#
# data = ("hello snappy! " * 100).to_slice
# compressed = Snappy.compress(data)
# restored = Snappy.decompress(compressed)
# restored == data # => true
# ```
module Snappy
  # Shard version string.
  VERSION = "1.0.2"

  # Raised when Snappy decompression encounters malformed, truncated, or
  # out-of-bounds input, or when a caller-supplied destination buffer or hash
  # table is too small.
  class Error < Exception
  end

  # :nodoc:
  HASH_BITS = 14

  # Required minimum length of a caller-supplied `Slice(UInt16)` hash table
  # passed to `compress_into`.
  HASH_SIZE = 1 << HASH_BITS

  # :nodoc:
  MAX_BLOCK_SIZE = 65_536

  # :nodoc:
  INPUT_MARGIN_BYTES = 15

  # :nodoc:
  MAX_COPY_OFFSET = 65_535

  # :nodoc:
  MAX_POOLED_TABLES = 32

  @@ht_mutex = Sync::Mutex.new
  @@ht_pool = [] of Slice(UInt16)

  extend self

  # Returns the worst-case compressed byte length for an input of `source_len` bytes.
  #
  # Raises `ArgumentError` if `source_len` is negative.
  #
  # ```
  # bound = Snappy.max_compressed_length(1024)
  # buf = Bytes.new(bound)
  # ```
  @[AlwaysInline]
  def max_compressed_length(source_len : Int32) : Int32
    raise ArgumentError.new("source_len must be non-negative, got #{source_len}") if source_len < 0
    32 + source_len + (source_len // 6)
  end

  # Reads the uncompressed byte length from a Snappy block header without decompressing.
  #
  # Returns `0` for an empty `input`. Raises `Snappy::Error` if the varint header
  # is truncated or overflows `Int32::MAX`.
  #
  # ```
  # compressed = Snappy.compress("hello world".to_slice)
  # Snappy.uncompressed_length(compressed) # => 11
  # ```
  @[AlwaysInline]
  def uncompressed_length(input : Bytes) : Int32
    return 0 if input.empty?
    ulen, _ = uncompressed_length(input.to_unsafe, input.size)
    ulen
  end

  # Reads the uncompressed byte length from a raw Snappy buffer pointer.
  #
  # Returns `{uncompressed_len, varint_bytes}`. Raises `Snappy::Error` if `len`
  # is negative or if the varint header is invalid or overflows `Int32::MAX`.
  #
  # ```
  # compressed = Snappy.compress("hello world".to_slice)
  # ulen, header_len = Snappy.uncompressed_length(compressed.to_unsafe, compressed.size)
  # ulen # => 11
  # ```
  @[AlwaysInline]
  def uncompressed_length(ptr : Pointer(UInt8), len : Int32) : {Int32, Int32}
    raise Error.new("Negative Snappy input length: #{len}") if len < 0
    return {0, 0} if len == 0
    uval, next_ptr = read_uvarint_ptr(ptr, ptr + len)
    if uval > Int32::MAX.to_u64
      raise Error.new("Snappy uncompressed length overflow: #{uval}")
    end
    {uval.to_i32, (next_ptr - ptr).to_i32}
  end

  # Compresses `input` into a newly allocated `Bytes` slice.
  #
  # NOTE: Allocates a buffer of `max_compressed_length(input.size)` bytes and
  # returns the zero-copy subslice `dst[0, written]`. Call `.dup` if you retain
  # the result long-term and want to release trailing capacity.
  #
  # ```
  # compressed = Snappy.compress("hello snappy!".to_slice)
  # ```
  def compress(input : Bytes) : Bytes
    dst = Bytes.new(max_compressed_length(input.size))
    written = compress_into(input, dst)
    dst[0, written]
  end

  # Compresses `input` directly into `output` without allocating a result buffer.
  #
  # `output.size` must be at least `max_compressed_length(input.size)`.
  # Optionally pass a caller-owned `hash_table` (`Slice(UInt16)` of size >=
  # `HASH_SIZE`) to avoid internal hash-table pool lookup overhead in tight loops.
  #
  # Returns the number of compressed bytes written. Raises `Snappy::Error` if
  # `output` or `hash_table` is too small.
  #
  # ```
  # data = ("snappy " * 64).to_slice
  # dst = Bytes.new(Snappy.max_compressed_length(data.size))
  # ht = Slice(UInt16).new(Snappy::HASH_SIZE, 0_u16)
  # written = Snappy.compress_into(data, dst, ht)
  # compressed = dst[0, written]
  # ```
  def compress_into(
    input : Bytes,
    output : Bytes,
    hash_table : Slice(UInt16)? = nil,
  ) : Int32
    needed = max_compressed_length(input.size)
    if output.size < needed
      raise Error.new("Snappy destination buffer too small: #{output.size} < #{needed}")
    end
    compress_into_ptr(input, output.to_unsafe, hash_table)
  end

  # Compresses `input` directly into `dst_ptr` without allocating a result buffer.
  #
  # The caller must ensure `dst_ptr` points to at least
  # `max_compressed_length(input.size)` writable bytes. Optional `hash_table`
  # (`Slice(UInt16)` of size >= `HASH_SIZE`) avoids pool lookup overhead.
  #
  # Returns the number of compressed bytes written.
  #
  # ```
  # data = ("snappy " * 64).to_slice
  # dst = Bytes.new(Snappy.max_compressed_length(data.size))
  # written = Snappy.compress_into(data, dst.to_unsafe)
  # ```
  def compress_into(
    input : Bytes,
    dst_ptr : Pointer(UInt8),
    hash_table : Slice(UInt16)? = nil,
  ) : Int32
    compress_into_ptr(input, dst_ptr, hash_table)
  end

  # Decompresses a Snappy-compressed block into a newly allocated `Bytes` slice.
  #
  # Raises `Snappy::Error` if `input` is malformed, truncated, or has trailing
  # or mismatched output bytes.
  #
  # ```
  # compressed = Snappy.compress("hello snappy!".to_slice)
  # String.new(Snappy.decompress(compressed)) # => "hello snappy!"
  # ```
  def decompress(input : Bytes) : Bytes
    return Bytes.empty if input.empty?
    s = input.to_unsafe
    s_end = s + input.size
    uncompressed_len, s = read_uvarint_ptr(s, s_end)
    if uncompressed_len > Int32::MAX.to_u64
      raise Error.new("Snappy uncompressed length overflow: #{uncompressed_len}")
    end
    ulen = uncompressed_len.to_i32
    if ulen == 0
      raise Error.new("Trailing bytes in empty Snappy block") unless s == s_end
      return Bytes.empty
    end
    remaining = (s_end - s).to_i64
    if ulen.to_i64 > remaining * 64_i64
      raise Error.new("Snappy uncompressed length #{ulen} exceeds maximum possible for #{remaining} compressed bytes")
    end

    dst = Bytes.new(ulen)
    decompress_body(s, s_end, dst.to_unsafe, ulen)
    dst
  end

  # Decompresses a Snappy-compressed block directly into `output` without allocating.
  #
  # Returns the exact number of uncompressed bytes written. Raises `Snappy::Error`
  # if `output` is smaller than the block's uncompressed length or if `input` is corrupt.
  #
  # ```
  # compressed = Snappy.compress("hello snappy!".to_slice)
  # out_buf = Bytes.new(Snappy.uncompressed_length(compressed))
  # written = Snappy.decompress_into(compressed, out_buf)
  # String.new(out_buf[0, written]) # => "hello snappy!"
  # ```
  def decompress_into(input : Bytes, output : Bytes) : Int32
    decompress_into(input, output.to_unsafe, output.size)
  end

  # Decompresses a Snappy-compressed block directly into `dst_ptr` (capacity `dst_cap`).
  #
  # Returns the exact number of uncompressed bytes written. Raises `Snappy::Error`
  # if `dst_cap` is negative, smaller than the uncompressed length, or if `input` is corrupt.
  #
  # ```
  # compressed = Snappy.compress("hello snappy!".to_slice)
  # out_buf = Bytes.new(Snappy.uncompressed_length(compressed))
  # written = Snappy.decompress_into(compressed, out_buf.to_unsafe, out_buf.size)
  # ```
  def decompress_into(input : Bytes, dst_ptr : Pointer(UInt8), dst_cap : Int32) : Int32
    raise Error.new("Negative destination capacity: #{dst_cap}") if dst_cap < 0
    return 0 if input.empty?
    s = input.to_unsafe
    s_end = s + input.size
    uncompressed_len, s = read_uvarint_ptr(s, s_end)
    if uncompressed_len > Int32::MAX.to_u64
      raise Error.new("Snappy uncompressed length overflow: #{uncompressed_len}")
    end
    ulen = uncompressed_len.to_i32
    if ulen == 0
      raise Error.new("Trailing bytes in empty Snappy block") unless s == s_end
      return 0
    end
    if ulen > dst_cap
      raise Error.new("Snappy output (#{ulen}) exceeds destination capacity (#{dst_cap})")
    end
    decompress_body(s, s_end, dst_ptr, ulen)
    ulen
  end

  private def acquire_hash_table : Slice(UInt16)
    @@ht_mutex.synchronize { @@ht_pool.pop? } || Slice(UInt16).new(HASH_SIZE, 0_u16)
  end

  private def release_hash_table(ht : Slice(UInt16)) : Nil
    @@ht_mutex.synchronize do
      @@ht_pool << ht if @@ht_pool.size < MAX_POOLED_TABLES
    end
  end

  private def compress_into_ptr(
    src : Bytes,
    dst_ptr : Pointer(UInt8),
    hash_table : Slice(UInt16)? = nil,
  ) : Int32
    n = src.size
    d = write_uvarint_ptr(dst_ptr, n.to_u64)
    return (d - dst_ptr).to_i32 if n == 0

    s = src.to_unsafe
    if n < 16
      d = emit_literal_slow(d, s, n)
      return (d - dst_ptr).to_i32
    end

    pooled : Slice(UInt16)? = nil
    table_ptr = if ht = hash_table
                  raise Error.new("Snappy hash table too small: #{ht.size} < #{HASH_SIZE}") if ht.size < HASH_SIZE
                  ht.to_unsafe
                else
                  ht = acquire_hash_table
                  pooled = ht
                  ht.to_unsafe
                end

    begin
      offset = 0
      while offset < n
        rem = n - offset
        block_len = rem > MAX_BLOCK_SIZE ? MAX_BLOCK_SIZE : rem
        d = compress_fragment(s + offset, block_len, d, table_ptr)
        offset += block_len
      end
      (d - dst_ptr).to_i32
    ensure
      release_hash_table(pooled) if pooled
    end
  end

  @[AlwaysInline]
  private def hash_u32(v : UInt32, shift : Int32) : Int32
    ((v &* 0x1e35a7bd_u32) >> shift).to_i32
  end

  private def compress_fragment(
    s : Pointer(UInt8),
    n : Int32,
    d : Pointer(UInt8),
    table_ptr : Pointer(UInt16),
  ) : Pointer(UInt8)
    return emit_literal_slow(d, s, n) if n < 16

    ht_bits = 8
    while ht_bits < HASH_BITS && (1 << ht_bits) < n
      ht_bits += 1
    end
    ht_size = 1 << ht_bits
    shift = 32 - ht_bits
    Intrinsics.memset(table_ptr.as(Void*), 0_u8, (ht_size << 1).to_u64, false)

    ip_limit = n - INPUT_MARGIN_BYTES
    ip = 1
    next_emit = 0
    cur_u32 = load_u32_le(s + 1)
    next_hash = hash_u32(cur_u32, shift)

    loop do
      skip = 32
      candidate = 0
      found = false

      loop do
        ip_next = ip &+ (skip >> 5)
        skip &+= 1
        break if ip_next > ip_limit

        next_u32 = load_u32_le(s + ip_next)
        h = next_hash
        next_hash = hash_u32(next_u32, shift)
        candidate = table_ptr[h].to_i32
        table_ptr[h] = ip.to_u16!
        if load_u32_le(s + candidate) == cur_u32
          found = true
          break
        end
        ip = ip_next
        cur_u32 = next_u32
      end

      break unless found

      if ip > next_emit
        d = emit_literal_fast(d, s + next_emit, ip &- next_emit)
      end

      done_block = false
      loop do
        base_ip = ip
        match_len = extend_match(s, candidate, ip, n)
        ip &+= match_len
        next_emit = ip
        d = emit_copy_ptr(d, base_ip &- candidate, match_len)
        if ip >= ip_limit
          done_block = true
          break
        end

        x = load_u64_le(s + (ip &- 1))
        prev_u32 = x.to_u32!
        curr_u32 = (x >> 8).to_u32!
        table_ptr[hash_u32(prev_u32, shift)] = (ip &- 1).to_u16!
        h = hash_u32(curr_u32, shift)
        candidate = table_ptr[h].to_i32
        table_ptr[h] = ip.to_u16!
        if load_u32_le(s + candidate) != curr_u32
          ip &+= 1
          cur_u32 = (x >> 16).to_u32!
          next_hash = hash_u32(cur_u32, shift)
          break
        end
      end

      break if done_block
    end

    if next_emit < n
      d = emit_literal_slow(d, s + next_emit, n - next_emit)
    end
    d
  end

  # Input bytes that must remain for `decompress_body`'s fast loop: a tag and one
  # whole 64-byte block, which covers any literal it handles, and the longest
  # copy element that may follow.
  private FAST_INPUT_SLACK = 68

  # Output bytes that must remain for the fast loop: the longest literal and the
  # longest copy it handles in one go, each written in whole blocks.
  private FAST_OUTPUT_SLACK = 128

  private def decompress_body(
    s : Pointer(UInt8),
    s_end : Pointer(UInt8),
    d_base : Pointer(UInt8),
    ulen : Int32,
  ) : Nil
    d = d_base
    d_end = d_base + ulen
    # Fast loop bounds; equal to the start (loop never entered) for small blocks.
    s_fast = (s_end - s) >= FAST_INPUT_SLACK ? s_end - (FAST_INPUT_SLACK - 1) : s
    d_fast = ulen >= FAST_OUTPUT_SLACK ? d_end - (FAST_OUTPUT_SLACK - 1) : d

    while s < s_end
      # Fast loop: with this much slack left on both sides, literals of up to 60
      # bytes and copies with 1- or 2-byte offsets need no further length checks.
      # Everything else breaks out to the fully checked code below.
      while s < s_fast && d < d_fast
        tag = s.value
        if (tag & 0x03_u8) == 0_u8
          len = (tag >> 2).to_i32 &+ 1
          break if len > 60
          copy_block(d, s + 1)
          s += len &+ 1
          d += len
          # A literal is nearly always followed by a copy, so go straight to it.
          tag = s.value
          next if (tag & 0x03_u8) == 0_u8
        end
        kind = tag & 0x03_u8
        break if kind == 3_u8
        # Which of the two copy forms comes next is hard to predict, so both are
        # decoded without branching. The 1-byte form holds 3 bits of length, plus
        # 4, and the top 3 bits of its offset; the 2-byte form 6 bits, plus 1.
        next_bytes = load_u16_le(s + 1).to_i32
        short = (kind & 1_u8).to_i32 # 1 for a 1-byte offset
        len = ((tag >> 2).to_i32 & (63 >> (short &* 3))) &+ 1 &+ (short &* 3)
        offset = (next_bytes & (0xFFFF >> (short << 3))) | (((tag >> 5).to_i32 &* short) << 8)
        s += kind &+ 1_u8
        written = d - d_base
        if offset == 0 || offset > written
          raise Error.new("Invalid Snappy copy offset #{offset} at pos #{written}")
        end
        if offset >= 16
          copy_block(d, d - offset)
        else
          expand_short_period(d, offset, len)
        end
        d += len
      end
      break if s >= s_end

      tag = s.value
      s += 1
      tag_type = tag & 0x03_u8

      if tag_type == 0_u8
        len_code = (tag >> 2).to_i32
        lit_len = if len_code < 60
                    len_code + 1
                  else
                    extra_bytes = len_code - 59
                    raise Error.new("Truncated Snappy literal length") if (s_end - s) < extra_bytes
                    val_u64 = case extra_bytes
                              when 1 then s[0].to_u64
                              when 2 then s[0].to_u64 | (s[1].to_u64 << 8)
                              when 3 then s[0].to_u64 | (s[1].to_u64 << 8) | (s[2].to_u64 << 16)
                              else        s[0].to_u64 | (s[1].to_u64 << 8) | (s[2].to_u64 << 16) | (s[3].to_u64 << 24)
                              end
                    s += extra_bytes
                    raise Error.new("Snappy literal length overflow") if val_u64 >= Int32::MAX.to_u64
                    (val_u64 + 1_u64).to_i32
                  end
        raise Error.new("Truncated Snappy literal payload") if (s_end - s) < lit_len
        raise Error.new("Snappy literal exceeds uncompressed size") if (d_end - d) < lit_len
        if lit_len <= 16 && (s_end - s) >= 16 && (d_end - d) >= 16
          Intrinsics.memcpy(d.as(Void*), s.as(Void*), 8_u64, false)
          if lit_len > 8
            Intrinsics.memcpy((d + 8).as(Void*), (s + 8).as(Void*), 8_u64, false)
          end
        else
          Intrinsics.memcpy(d.as(Void*), s.as(Void*), lit_len.to_u64, false)
        end
        s += lit_len
        d += lit_len
      elsif tag_type == 1_u8
        raise Error.new("Truncated Snappy copy-1") if s >= s_end
        copy_len = ((tag >> 2) & 0x07_u8).to_i32 + 4
        offset = (((tag & 0xE0_u8).to_i32) << 3) | s.value.to_i32
        s += 1
        d = copy_match_ptr(d_base, d, d_end, offset.to_u32, copy_len)
      elsif tag_type == 2_u8
        raise Error.new("Truncated Snappy copy-2") if (s_end - s) < 2
        copy_len = (tag >> 2).to_i32 + 1
        offset = s[0].to_u32 | (s[1].to_u32 << 8)
        s += 2
        d = copy_match_ptr(d_base, d, d_end, offset, copy_len)
      else
        raise Error.new("Truncated Snappy copy-4") if (s_end - s) < 4
        copy_len = (tag >> 2).to_i32 + 1
        offset = s[0].to_u32 |
                 (s[1].to_u32 << 8) |
                 (s[2].to_u32 << 16) |
                 (s[3].to_u32 << 24)
        s += 4
        d = copy_match_ptr(d_base, d, d_end, offset, copy_len)
      end
    end

    out_len = (d - d_base).to_i32
    raise Error.new("Snappy output size mismatch: expected #{ulen}, got #{out_len}") unless out_len == ulen
  end

  @[AlwaysInline]
  private def copy_match_ptr(
    d_base : Pointer(UInt8),
    d : Pointer(UInt8),
    d_end : Pointer(UInt8),
    offset_u32 : UInt32,
    copy_len : Int32,
  ) : Pointer(UInt8)
    written = d - d_base
    if offset_u32 == 0_u32 || offset_u32.to_i64 > written
      raise Error.new("Invalid Snappy copy offset #{offset_u32} at pos #{written}")
    end
    raise Error.new("Snappy copy exceeds uncompressed size") if (d_end - d) < copy_len
    offset = offset_u32.to_i32
    src = d - offset
    if offset >= 8 && (d_end - d) >= 16
      if copy_len <= 8
        Intrinsics.memcpy(d.as(Void*), src.as(Void*), 8_u64, false)
      elsif copy_len <= 16
        Intrinsics.memcpy(d.as(Void*), src.as(Void*), 8_u64, false)
        Intrinsics.memcpy((d + 8).as(Void*), (src + 8).as(Void*), 8_u64, false)
      else
        off = 0
        while off + 8 <= copy_len
          Intrinsics.memcpy((d + off).as(Void*), (src + off).as(Void*), 8_u64, false)
          off += 8
        end
        if off < copy_len
          Intrinsics.memcpy((d + copy_len - 8).as(Void*), (src + copy_len - 8).as(Void*), 8_u64, false)
        end
      end
    elsif offset >= copy_len
      Intrinsics.memcpy(d.as(Void*), src.as(Void*), copy_len.to_u64, false)
    elsif offset == 1
      Intrinsics.memset(d.as(Void*), src.value, copy_len.to_u64, false)
    else
      k = 0
      while k < copy_len
        d[k] = src[k]
        k += 1
      end
    end
    d + copy_len
  end

  @[AlwaysInline]
  private def load_u16_le(p : Pointer(UInt8)) : UInt16
    {% if flag?(:big_endian) %}
      p[0].to_u16 | (p[1].to_u16 << 8)
    {% else %}
      val = 0_u16
      Intrinsics.memcpy(pointerof(val).as(Void*), p.as(Void*), 2_u64, false)
      val
    {% end %}
  end

  # Copies 64 bytes in 16-byte blocks, however many the caller needs, as that is
  # quicker than branching on a length. `src` may overlap `dst` only if it starts
  # at least 16 bytes before it.
  @[AlwaysInline]
  private def copy_block(dst : Pointer(UInt8), src : Pointer(UInt8)) : Nil
    Intrinsics.memcpy(dst.as(Void*), src.as(Void*), 16_u64, false)
    Intrinsics.memcpy((dst + 16).as(Void*), (src + 16).as(Void*), 16_u64, false)
    Intrinsics.memcpy((dst + 32).as(Void*), (src + 32).as(Void*), 16_u64, false)
    Intrinsics.memcpy((dst + 48).as(Void*), (src + 48).as(Void*), 16_u64, false)
  end

  # Repeats the `offset` (1..15) bytes before `dst` for `len` (1..64) bytes,
  # writing at most 64 bytes.
  @[AlwaysInline]
  private def expand_short_period(dst : Pointer(UInt8), offset : Int32, len : Int32) : Nil
    # Repeated 1-, 2-, 4-, and 8-byte values, as found in columns of numbers.
    if (offset & (offset &- 1)) == 0
      word = case offset
             when 8 then load_u64_le(dst - 8)
             when 4 then load_u32_le(dst - 4).to_u64 &* 0x0000_0001_0000_0001_u64
             when 2 then load_u16_le(dst - 2).to_u64 &* 0x0001_0001_0001_0001_u64
             else        (dst - 1).value.to_u64 &* 0x0101_0101_0101_0101_u64
             end
      fill_words(dst, word, 0)
      fill_words(dst, word, 16)
      if len > 32
        fill_words(dst, word, 32)
        fill_words(dst, word, 48)
      end
      return
    end

    src = dst - offset
    off = 0
    if offset < 8
      while off < 8
        dst[off] = src[off]
        off &+= 1
      end
      # Any multiple of the period repeats the pattern; use one >= 8 so each
      # 8-byte load only reads bytes that are already written.
      period = offset
      while period < 8
        period &+= offset
      end
      src = dst - period
    end
    while off < len
      Intrinsics.memcpy((dst + off).as(Void*), (src + off).as(Void*), 8_u64, false)
      off &+= 8
    end
  end

  # Writes the little-endian `word` twice at `dst + at`.
  @[AlwaysInline]
  private def fill_words(dst : Pointer(UInt8), word : UInt64, at : Int32) : Nil
    {% if flag?(:big_endian) %}
      word = word.byte_swap
    {% end %}
    Intrinsics.memcpy((dst + at).as(Void*), pointerof(word).as(Void*), 8_u64, false)
    Intrinsics.memcpy((dst + at + 8).as(Void*), pointerof(word).as(Void*), 8_u64, false)
  end

  @[AlwaysInline]
  private def load_u32_le(p : Pointer(UInt8)) : UInt32
    {% if flag?(:big_endian) %}
      p[0].to_u32 | (p[1].to_u32 << 8) | (p[2].to_u32 << 16) | (p[3].to_u32 << 24)
    {% else %}
      val = 0_u32
      Intrinsics.memcpy(pointerof(val).as(Void*), p.as(Void*), 4_u64, false)
      val
    {% end %}
  end

  @[AlwaysInline]
  private def load_u64_le(p : Pointer(UInt8)) : UInt64
    {% if flag?(:big_endian) %}
      load_u32_le(p).to_u64 | (load_u32_le(p + 4).to_u64 << 32)
    {% else %}
      val = 0_u64
      Intrinsics.memcpy(pointerof(val).as(Void*), p.as(Void*), 8_u64, false)
      val
    {% end %}
  end

  @[AlwaysInline]
  private def extend_match(s : Pointer(UInt8), candidate : Int32, ip : Int32, n : Int32) : Int32
    match_len = 4
    {% unless flag?(:big_endian) %}
      limit8 = n &- 8
      while (ip &+ match_len) <= limit8
        diff = load_u64_le(s + (candidate &+ match_len)) ^ load_u64_le(s + (ip &+ match_len))
        if diff == 0_u64
          match_len &+= 8
        else
          return match_len &+ (diff.trailing_zeros_count >> 3).to_i32!
        end
      end
    {% end %}
    while (ip &+ match_len) < n && s[candidate &+ match_len] == s[ip &+ match_len]
      match_len &+= 1
    end
    match_len
  end

  @[AlwaysInline]
  private def emit_literal_fast(d : Pointer(UInt8), lit : Pointer(UInt8), len : Int32) : Pointer(UInt8)
    n = len &- 1
    if n < 60
      d.value = (n << 2).to_u8!
      d += 1
      if len <= 16
        Intrinsics.memcpy(d.as(Void*), lit.as(Void*), 8_u64, false)
        if len > 8
          Intrinsics.memcpy((d + 8).as(Void*), (lit + 8).as(Void*), 8_u64, false)
        end
        return d + len
      end
    else
      d = emit_literal_header(d, n)
    end
    Intrinsics.memcpy(d.as(Void*), lit.as(Void*), len.to_u64, false)
    d + len
  end

  @[AlwaysInline]
  private def emit_literal_slow(d : Pointer(UInt8), lit : Pointer(UInt8), len : Int32) : Pointer(UInt8)
    return d if len == 0
    n = len &- 1
    if n < 60
      d.value = (n << 2).to_u8!
      d += 1
    else
      d = emit_literal_header(d, n)
    end
    Intrinsics.memcpy(d.as(Void*), lit.as(Void*), len.to_u64, false)
    d + len
  end

  @[AlwaysInline]
  private def emit_literal_header(d : Pointer(UInt8), n : Int32) : Pointer(UInt8)
    if n < (1 << 8)
      d[0] = (60 << 2).to_u8!
      d[1] = n.to_u8!
      d + 2
    elsif n < (1 << 16)
      d[0] = (61 << 2).to_u8!
      d[1] = n.to_u8!
      d[2] = (n >> 8).to_u8!
      d + 3
    elsif n < (1 << 24)
      d[0] = (62 << 2).to_u8!
      d[1] = n.to_u8!
      d[2] = (n >> 8).to_u8!
      d[3] = (n >> 16).to_u8!
      d + 4
    else
      d[0] = (63 << 2).to_u8!
      d[1] = n.to_u8!
      d[2] = (n >> 8).to_u8!
      d[3] = (n >> 16).to_u8!
      d[4] = (n >> 24).to_u8!
      d + 5
    end
  end

  @[AlwaysInline]
  private def emit_copy_ptr(d : Pointer(UInt8), offset : Int32, length : Int32) : Pointer(UInt8)
    if length <= 11 && offset < 2048
      d[0] = 1_u8 | (((length &- 4) << 2).to_u8!) | (((offset >> 8) << 5).to_u8!)
      d[1] = offset.to_u8!
      return d + 2
    end
    rem = length
    while rem >= 68
      d = emit_copy_2_ptr(d, offset, 64)
      rem &-= 64
    end
    if rem > 64
      d = emit_copy_2_ptr(d, offset, 60)
      rem &-= 60
    end
    if rem >= 4 && rem <= 11 && offset < 2048
      d[0] = 1_u8 | (((rem &- 4) << 2).to_u8!) | (((offset >> 8) << 5).to_u8!)
      d[1] = offset.to_u8!
      d + 2
    else
      emit_copy_2_ptr(d, offset, rem)
    end
  end

  @[AlwaysInline]
  private def emit_copy_2_ptr(d : Pointer(UInt8), offset : Int32, length : Int32) : Pointer(UInt8)
    d[0] = 2_u8 | (((length &- 1) << 2).to_u8!)
    d[1] = offset.to_u8!
    d[2] = (offset >> 8).to_u8!
    d + 3
  end

  @[AlwaysInline]
  private def read_uvarint_ptr(s : Pointer(UInt8), s_end : Pointer(UInt8)) : {UInt64, Pointer(UInt8)}
    res = 0_u64
    shift = 0
    p = s
    loop do
      raise Error.new("Unexpected EOF in Snappy varint") if p >= s_end
      b = p.value
      p += 1
      res |= ((b & 0x7F_u8).to_u64 << shift)
      return {res, p} if (b & 0x80_u8) == 0_u8
      shift += 7
      raise Error.new("Snappy varint overflow") if shift >= 64
    end
  end

  @[AlwaysInline]
  private def write_uvarint_ptr(d : Pointer(UInt8), v : UInt64) : Pointer(UInt8)
    n = v
    p = d
    while n >= 0x80_u64
      p.value = ((n & 0x7F_u64) | 0x80_u64).to_u8
      p += 1
      n >>= 7
    end
    p.value = n.to_u8
    p + 1
  end
end
