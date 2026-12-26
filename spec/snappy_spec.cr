require "./spec_helper"

private def lcg_bytes(size : Int32, seed : UInt64 = 0x1234_5678_9ABC_DEF0_u64) : Bytes
  state = seed
  Bytes.new(size) do
    state = state &* 6364136223846793005_u64 &+ 1442695040888963407_u64
    ((state >> 33) & 0xFF_u64).to_u8
  end
end

describe Snappy do
  describe ".max_compressed_length" do
    it "matches Google Snappy formula 32 + n + n/6" do
      Snappy.max_compressed_length(0).should eq(32)
      Snappy.max_compressed_length(1).should eq(33)
      Snappy.max_compressed_length(60).should eq(102)
      Snappy.max_compressed_length(65_536).should eq(32 + 65_536 + (65_536 // 6))
      Snappy.max_compressed_length(1_048_576).should eq(32 + 1_048_576 + (1_048_576 // 6))
    end

    it "rejects negative source_len" do
      expect_raises(ArgumentError) { Snappy.max_compressed_length(-1) }
    end
  end

  describe "round-trip compression and decompression" do
    it "handles empty input" do
      compressed = Snappy.compress(Bytes.empty)
      compressed.should eq(Bytes[0_u8])
      Snappy.uncompressed_length(compressed).should eq(0)
      Snappy.uncompressed_length(compressed.to_unsafe, compressed.size).should eq({0, 1})
      Snappy.decompress(compressed).should eq(Bytes.empty)
      Snappy.decompress(Bytes.empty).should eq(Bytes.empty)
    end

    it "handles 1-byte and tiny inputs (1..32 bytes)" do
      (1..32).each do |n|
        data = Bytes.new(n) { |i| ((i * 37 + 13) & 0xFF).to_u8 }
        compressed = Snappy.compress(data)
        Snappy.uncompressed_length(compressed).should eq(n)
        ulen, vbytes = Snappy.uncompressed_length(compressed.to_unsafe, compressed.size)
        ulen.should eq(n)
        vbytes.should eq(1)
        Snappy.decompress(compressed).should eq(data)
      end
    end

    it "handles incompressible random data across sizes" do
      [64, 512, 4_096, 65_536, 70_000, 262_144].each do |n|
        data = lcg_bytes(n, seed: n.to_u64 &* 0x9E37_79B9_7F4A_7C15_u64)
        compressed = Snappy.compress(data)
        compressed.size.should be <= Snappy.max_compressed_length(n)
        Snappy.uncompressed_length(compressed).should eq(n)
        Snappy.decompress(compressed).should eq(data)
      end
    end

    it "achieves high compression ratio on highly repetitive data" do
      # Single repeated byte (exercises offset == 1 RLE copy path)
      zeros = Bytes.new(100_000, 0x41_u8)
      comp_zeros = Snappy.compress(zeros)
      comp_zeros.size.should be < 6_000
      Snappy.decompress(comp_zeros).should eq(zeros)

      # Small period overlapping copies (offsets 2, 3, 5, 7)
      [2, 3, 5, 7, 13].each do |period|
        pattern = Bytes.new(32_768) { |i| ((i % period) + 65).to_u8 }
        comp = Snappy.compress(pattern)
        comp.size.should be < pattern.size // 8
        Snappy.decompress(comp).should eq(pattern)
      end
    end

    it "round-trips 64KB+ and 1MB+ structured text and binary payloads" do
      # Multi-fragment 64KB boundary tests
      [65_535, 65_536, 65_537, 131_072, 1_200_000].each do |n|
        phrase = "The quick brown fox jumps over the lazy dog. 0123456789! ".to_slice
        data = Bytes.new(n) { |i| phrase[i % phrase.size] }
        compressed = Snappy.compress(data)
        compressed.size.should be < n // 4
        ulen, vbytes = Snappy.uncompressed_length(compressed.to_unsafe, compressed.size)
        ulen.should eq(n)
        vbytes.should eq(n < 16_384 ? 2 : 3)
        Snappy.decompress(compressed).should eq(data)
      end
    end

    it "supports zero-alloc compress_into and decompress_into with reusable buffers" do
      data = ("{" + %("id":12345,"name":"alpha-beta-gamma","active":true) + "}\n").to_slice
      big = Bytes.new(data.size * 500)
      500.times { |i| data.copy_to(big[i * data.size, data.size]) }

      comp_buf = Bytes.new(Snappy.max_compressed_length(big.size))
      out_buf = Bytes.new(big.size)
      ht = Slice(UInt16).new(Snappy::HASH_SIZE, 0_u16)

      comp_len = Snappy.compress_into(big, comp_buf)
      out_len = Snappy.decompress_into(comp_buf[0, comp_len], out_buf)
      out_len.should eq(big.size)
      out_buf[0, out_len].should eq(big)

      # With explicit caller-owned hash table
      comp_len2 = Snappy.compress_into(big, comp_buf, hash_table: ht)
      comp_len2.should eq(comp_len)
      out_len2 = Snappy.decompress_into(comp_buf[0, comp_len2], out_buf)
      out_len2.should eq(big.size)
      out_buf[0, out_len2].should eq(big)
    end

    it "decodes hand-crafted copy-4 tags correctly" do
      # Uncompressed len = 10: literal "abcd" (4 bytes), then copy-4 len=6 offset=4 -> "abcdabcdab"
      encoded = Bytes[
        10_u8,       # varint: 10
        (3_u8 << 2), # literal len = 4
        'a'.ord.to_u8, 'b'.ord.to_u8, 'c'.ord.to_u8, 'd'.ord.to_u8,
        3_u8 | ((6 - 1) << 2),  # copy-4, len = 6
        4_u8, 0_u8, 0_u8, 0_u8, # offset = 4 (LE UInt32)
      ]
      Snappy.decompress(encoded).should eq("abcdabcdab".to_slice)
    end
  end

  describe "error handling" do
    it "rejects truncated varint" do
      expect_raises(Snappy::Error, /varint/i) { Snappy.uncompressed_length(Bytes[0x80_u8]) }
      expect_raises(Snappy::Error, /varint/i) { Snappy.decompress(Bytes[0x80_u8, 0x80_u8]) }
    end

    it "rejects overflowing varint" do
      bad = Bytes.new(11, 0x80_u8)
      bad[10] = 0x01_u8
      expect_raises(Snappy::Error, /overflow/i) { Snappy.uncompressed_length(bad) }
      expect_raises(Snappy::Error, /overflow/i) { Snappy.decompress(bad) }

      # Valid 64-bit varint > Int32::MAX (2^32)
      too_big = Bytes[0x80_u8, 0x80_u8, 0x80_u8, 0x80_u8, 0x10_u8]
      expect_raises(Snappy::Error, /overflow/i) { Snappy.uncompressed_length(too_big) }
      expect_raises(Snappy::Error, /overflow/i) { Snappy.decompress(too_big) }
    end

    it "rejects invalid copy offsets (zero, out-of-range, truncated)" do
      # Copy-1 with offset 0
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[8_u8, (3_u8 << 2), 1_u8, 2_u8, 3_u8, 4_u8, 1_u8, 0_u8])
      end

      # Copy-1 with offset > written bytes
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[8_u8, (1_u8 << 2), 1_u8, 2_u8, 1_u8, 10_u8])
      end

      # Copy-2 with offset 0
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 2_u8 | (3_u8 << 2), 0_u8, 0_u8])
      end

      # Copy-4 with huge 32-bit offset
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 3_u8 | (3_u8 << 2), 0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8])
      end

      # Truncated copy-1 / copy-2 / copy-4
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 1_u8]) }
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 2_u8, 1_u8]) }
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 3_u8, 1_u8, 0_u8]) }
    end

    it "rejects truncated literals and size mismatches" do
      # Literal claims 4 bytes, only 2 present
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[4_u8, (3_u8 << 2), 1_u8, 2_u8]) }
      # Header claims 10 bytes, stream only produces 2
      expect_raises(Snappy::Error, /mismatch/i) { Snappy.decompress(Bytes[10_u8, (1_u8 << 2), 1_u8, 2_u8]) }
      # Literal exceeds declared uncompressed length
      expect_raises(Snappy::Error, /exceeds/i) { Snappy.decompress(Bytes[2_u8, (3_u8 << 2), 1_u8, 2_u8, 3_u8, 4_u8]) }
      # Trailing bytes when header says 0
      expect_raises(Snappy::Error) { Snappy.decompress(Bytes[0_u8, 0_u8]) }
    end

    it "rejects undersized destination buffers" do
      data = "hello world repeated hello world repeated".to_slice
      compressed = Snappy.compress(data)
      expect_raises(Snappy::Error) { Snappy.compress_into(data, Bytes.new(4)) }
      expect_raises(Snappy::Error) { Snappy.decompress_into(compressed, Bytes.new(4)) }
    end
  end

  describe "concurrency" do
    it "is thread/fiber-safe under parallel compression and decompression" do
      payloads = Array(Bytes).new(8) do |idx|
        Bytes.new(16_384) { |i| (((i // 7) + idx * 19 + (i % 13)) & 0xFF).to_u8 }
      end
      ch = Channel(Bool).new(8)
      8.times do |idx|
        spawn do
          data = payloads[idx]
          comp_buf = Bytes.new(Snappy.max_compressed_length(data.size))
          out_buf = Bytes.new(data.size)
          ok = true
          20.times do
            clen = Snappy.compress_into(data, comp_buf)
            dlen = Snappy.decompress_into(comp_buf[0, clen], out_buf)
            if dlen != data.size || out_buf[0, dlen] != data
              ok = false
              break
            end
          end
          ch.send(ok)
        end
      end
      8.times { ch.receive.should be_true }
    end
  end
end

# Straightforward byte-at-a-time decoder used as an oracle for `Snappy.decompress`.
private def reference_decode(ops : Array({Symbol, Int32, Int32}), literals : Random) : {Bytes, Bytes}
  body = IO::Memory.new
  decoded = [] of UInt8
  ops.each do |kind, len, offset|
    case kind
    when :literal
      data = literals.random_bytes(len)
      n = len - 1
      if n < 60
        body.write_byte((n << 2).to_u8)
      elsif n < 256
        body.write_byte((60 << 2).to_u8)
        body.write_byte(n.to_u8)
      else
        body.write_byte((61 << 2).to_u8)
        body.write_bytes(n.to_u16, IO::ByteFormat::LittleEndian)
      end
      body.write(data)
      decoded.concat(data)
    when :copy1
      body.write_byte((1 | ((len - 4) << 2) | ((offset >> 8) << 5)).to_u8)
      body.write_byte((offset & 0xFF).to_u8)
      len.times { decoded.push(decoded[decoded.size - offset]) }
    else
      body.write_byte((2 | ((len - 1) << 2)).to_u8)
      body.write_bytes(offset.to_u16, IO::ByteFormat::LittleEndian)
      len.times { decoded.push(decoded[decoded.size - offset]) }
    end
  end

  stream = IO::Memory.new
  n = decoded.size
  while n >= 0x80
    stream.write_byte((n & 0x7F | 0x80).to_u8)
    n >>= 7
  end
  stream.write_byte(n.to_u8)
  stream.write(body.to_slice)
  {stream.to_slice, Slice.new(decoded.to_unsafe, decoded.size).dup}
end

private def random_ops(rng : Random) : Array({Symbol, Int32, Int32})
  first = rng.rand(1..80)
  ops = [{:literal, first, 0}]
  size = first
  rng.rand(0..40).times do
    # Favour short offsets, where source and destination overlap.
    max_offset = rng.next_bool ? Math.min(size, 20) : Math.min(size, 2_000)
    case rng.rand(3)
    when 0
      len = rng.rand(10) == 0 ? rng.rand(1..400) : rng.rand(1..70)
      ops << {:literal, len, 0}
    when 1
      len = rng.rand(4..11)
      ops << {:copy1, len, rng.rand(1..max_offset)}
    else
      len = rng.rand(1..64)
      ops << {:copy2, len, rng.rand(1..max_offset)}
    end
    size += len
  end
  ops
end

describe "Snappy decoder differential tests" do
  it "expands every copy offset and length combination, at and away from the buffer end" do
    rng = Random.new(7)
    (1..40).each do |offset|
      (1..64).each do |len|
        [0, 100].each do |tail|
          ops = [{:literal, 40, 0}, {:copy2, len, offset}]
          ops << {:literal, tail, 0} if tail > 0
          stream, expected = reference_decode(ops, rng)
          Snappy.decompress(stream).should eq(expected)
        end
      end
    end
  end

  it "matches a reference decoder on random streams without writing past the output" do
    rng = Random.new(42)
    3_000.times do
      stream, expected = reference_decode(random_ops(rng), rng)
      guarded = Bytes.new(expected.size + 64, 0xA5_u8)
      Snappy.decompress_into(stream, guarded.to_unsafe, expected.size).should eq(expected.size)
      guarded[0, expected.size].should eq(expected)
      guarded[expected.size, 64].all?(0xA5_u8).should be_true
    end
  end

  it "never writes out of bounds for truncated or corrupted streams" do
    rng = Random.new(99)
    3_000.times do
      stream, expected = reference_decode(random_ops(rng), rng)
      bad = stream.dup
      if rng.next_bool
        bad = bad[0, rng.rand(1..bad.size)].dup
      else
        rng.rand(1..4).times { bad[rng.rand(bad.size)] = rng.rand(256).to_u8 }
      end
      guarded = Bytes.new(expected.size + 64, 0xA5_u8)
      begin
        Snappy.decompress_into(bad, guarded.to_unsafe, expected.size)
      rescue Snappy::Error
      end
      guarded[expected.size, 64].all?(0xA5_u8).should be_true
    end
  end

  it "rejects declared uncompressed lengths impossible for the input size" do
    # 5-byte varint declaring 2 GiB - 1 followed by 2 body bytes (7 bytes total)
    bomb = Bytes[0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8, 0x07_u8, 0x00_u8, 0x41_u8]
    expect_raises(Snappy::Error, /exceeds maximum possible/) do
      Snappy.decompress(bomb)
    end
  end
end
